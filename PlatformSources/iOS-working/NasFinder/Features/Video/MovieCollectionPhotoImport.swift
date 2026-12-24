import CoreTransferable
import Photos
import PhotosUI
import SwiftUI

private final class CollectionSelectedMovie: Transferable, Sendable {
    let url: URL
    let title: String

    init(url: URL, title: String) { self.url = url; self.title = title }
    deinit { try? FileManager.default.removeItem(at: url) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let original = received.file
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(original.pathExtension.isEmpty ? "mov" : original.pathExtension)
            do {
                try FileManager.default.copyItem(at: original, to: copy)
                try Task.checkCancellation()
                return Self(url: copy, title: original.deletingPathExtension().lastPathComponent)
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
        }
    }
}

struct MovieCollectionPhotoImport: Identifiable {
    let id = UUID()
    let calendar: Bool
    let privateOrigin: Bool
}

struct MovieCollectionPhotoImportSheet: View {
    let choice: MovieCollectionPhotoImport
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var privacy = PrivacyMode.shared
    @State private var day = Date()
    @State private var items: [PhotosPickerItem] = []
    @State private var selected: [PHAsset] = []
    @State private var assets: [PHAsset] = []
    @State private var access = LocalPhotoLibraryCalendarService.authorizationStatus
    @State private var work: Task<Void, Never>?
    @State private var completed = 0
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if choice.calendar {
                        if access == .authorized || access == .limited {
                            DatePicker("촬영일", selection: $day, displayedComponents: .date).datePickerStyle(.graphical)
                            let picked = Set(selected.map(\.localIdentifier))
                            if assets.isEmpty { Text("이 날짜에 선택할 영상이 없습니다.").foregroundStyle(.secondary) }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94))]) {
                                ForEach(assets, id: \.localIdentifier) { asset in
                                    LocalPhotoLibraryAssetCell(asset: asset, isSelected: picked.contains(asset.localIdentifier)) {
                                        if picked.contains(asset.localIdentifier) { selected.removeAll { $0.localIdentifier == asset.localIdentifier } }
                                        else { selected.append(asset) }
                                    }
                                }
                            }
                        } else if access == .notDetermined {
                            Button("촬영 달력에 사진 접근 허용") { Task { access = await LocalPhotoLibraryCalendarService.requestAccess() } }
                        } else { Text("촬영 달력을 볼 수 없습니다. 사진 보관함에서 영상을 직접 고를 수 있습니다.") }
                    }
                    if !choice.calendar || (access != .authorized && access != .limited) {
                        PhotosPicker(selection: $items, maxSelectionCount: nil, selectionBehavior: .ordered, matching: .videos) {
                            Label("사진 보관함에서 영상 고르기", systemImage: "photo.on.rectangle")
                        }
                    }
                    if let notice { Text(notice).foregroundStyle(.secondary) }
                }.disabled(work != nil).padding()
            }
            .navigationTitle("완성 영화 가져오기")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(work == nil ? "닫기" : "중단") { work?.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    let count = selected.count + items.count
                    Button(work == nil ? "\(count)개 가져오기" : "\(completed)/\(count)") { begin() }
                        .disabled(count == 0 || work != nil)
                }
            }
            .task(id: CalendarQuery(day: day, allowed: choice.calendar && (access == .authorized || access == .limited))) {
                if choice.calendar && (access == .authorized || access == .limited) {
                    assets = LocalPhotoLibraryCalendarService.assets(on: day, calendar: .current).filter { $0.mediaType == .video }
                }
            }
        }
        .onChange(of: privacy.epoch) { _, _ in work?.cancel(); dismiss() }
        .onDisappear { work?.cancel() }
    }

    private struct CalendarQuery: Equatable { let day: Date; let allowed: Bool }

    private func begin() {
        guard work == nil, !choice.privateOrigin || privacy.isActive else { return }
        let assetsToCopy = selected, itemsToCopy = items
        completed = 0
        notice = nil
        work = Task { @MainActor in
            defer { work = nil }
            var savedAssets = Set<String>(), savedItems: [PhotosPickerItem] = []
            for asset in assetsToCopy {
                if Task.isCancelled { return }
                do {
                    let copy = try await LocalPhotoLibraryCalendarService.exportOriginal(for: asset)
                    defer { try? FileManager.default.removeItem(at: copy.url) }
                    try Task.checkCancellation()
                    let name = LocalPhotoLibraryCalendarService.originalFilename(for: asset) ?? "완성 영화"
                    if await save(copy.url, title: (name as NSString).deletingPathExtension) {
                        savedAssets.insert(asset.localIdentifier)
                    }
                } catch {}
                completed += 1
            }
            for (i, item) in itemsToCopy.enumerated() {
                if Task.isCancelled { return }
                do {
                    guard let copy = try await item.loadTransferable(type: CollectionSelectedMovie.self) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    defer { withExtendedLifetime(copy) {} }
                    try Task.checkCancellation()
                    if await save(copy.url, title: copy.title.isEmpty ? "사진 보관함 영화 \(i + 1)" : copy.title) { savedItems.append(item) }
                } catch {}
                completed += 1
            }
            guard !Task.isCancelled else { return }
            selected.removeAll { savedAssets.contains($0.localIdentifier) }
            items.removeAll { savedItems.contains($0) }
            if selected.isEmpty && items.isEmpty { dismiss() }
            else { notice = "가져오지 못한 영상 \(selected.count + items.count)개를 다시 시도할 수 있습니다." }
        }
    }

    private func save(_ url: URL, title: String) async -> Bool {
        guard !Task.isCancelled, !choice.privateOrigin || privacy.isActive else { return false }
        return await MovieCollectionStore.shared.add(from: url, title: title, isImported: true, isPrivate: choice.privateOrigin) != nil
    }
}
