import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Imports the rendered file offered by HanClip's file exporter. Its edit list lives in HanClip.
struct HanClipFinishedMovieImportView: View {
    @EnvironmentObject private var inbox: SharedInboxStore
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var importing = false
    @State private var message: String?
    @State private var savedID: UUID?
    @State private var previewItem: RemoteFileItem?
    @State private var pickerPrivate: Bool?
    @ObservedObject private var privacy = PrivacyMode.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("한클립에서 ‘파일 앱으로 개봉’한 MP4를 선택하세요. 폰하드에 사본을 보관합니다.")
                    Text("원래 장면·자막·음악을 따로 고치려면 한클립의 기존 작품을 여세요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        savedID = nil
                        message = nil
                        pickerPrivate = privacy.isActive
                        picking = true
                    } label: {
                        Label("MP4 선택", systemImage: "folder")
                    }
                    .disabled(importing)
                    if importing { ProgressView("완성본을 확인하고 있어요") }
                    if let message, pickerPrivate != true || privacy.isActive { Text(message) }
                    if let savedID, pickerPrivate != true || privacy.isActive, inbox.records.contains(where: { $0.id == savedID }) {
                        Button("완성본 재생") {
                            guard pickerPrivate != true || PrivacyMode.currentlyActive else { return }
                            inbox.reload()
                            guard let record = inbox.records.first(where: { $0.id == savedID }) else {
                                self.savedID = nil
                                message = "폰하드에서 이 파일을 찾을 수 없습니다."
                                return
                            }
                            previewItem = LocalInboxFileService.browserItem(for: record)
                        }
                    }
                }
            }
            .navigationTitle("한클립 완성본 가져오기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }.disabled(importing)
                }
            }
        }
        .interactiveDismissDisabled(importing)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.mpeg4Movie]) { result in
            switch result {
            case .success(let url):
                guard let privateCopy = pickerPrivate else { return }
                savedID = nil
                message = nil
                importing = true
                Task {
                    defer { importing = false }
                    do {
                        let item = try await HanClipFinishedMovieImport.save(url, isPrivate: privateCopy)
                        inbox.reload()
                        savedID = item.id
                        message = item.alreadyPresent ? "같은 완성본이 폰하드에 있습니다." : "완성본을 폰하드에 보관했습니다."
                    } catch {
                        message = "가져오지 못했습니다. \(error.localizedDescription)"
                    }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
        .fullScreenCover(item: $previewItem) { item in
            RemotePreviewView(item: item, sequentialItems: [item], service: LocalInboxFileService())
        }
    }
}

private actor HanClipFinishedMovieImport {
    struct Result: Sendable {
        let id: UUID
        let alreadyPresent: Bool
    }

    private static let writer = HanClipFinishedMovieImport()

    nonisolated static func save(_ url: URL, isPrivate: Bool) async throws -> Result {
        let snapshot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hanclip-import-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        // A provider can change the selected file. Inspect and commit the same coordinated snapshot.
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { source in
            do {
                let facts = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard facts.isRegularFile == true, facts.isSymbolicLink != true else { throw ImportError.invalidVideo }
                try FileManager.default.copyItem(at: source, to: snapshot)
            } catch { copyError = error }
        }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
        let file = try FileHandle(forReadingFrom: snapshot)
        let header: Data
        do {
            defer { try? file.close() }
            header = try file.read(upToCount: 12) ?? Data()
        }
        guard header.count == 12, header[4..<8].elementsEqual("ftyp".utf8),
              !header[8..<12].elementsEqual("qt  ".utf8) else { throw ImportError.invalidVideo }
        let asset = AVURLAsset(url: snapshot)
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, !tracks.isEmpty else { throw ImportError.invalidVideo }
        return try await writer.commit(snapshot, filename: url.lastPathComponent, isPrivate: isPrivate)
    }

    /// There is no suspension between checking existing bytes and committing. Two imports share this writer.
    private func commit(_ snapshot: URL, filename: String, isPrivate: Bool) throws -> Result {
        let size = try snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size > 0 else { throw ImportError.invalidVideo }
        let records = try SharedInbox.records()
        let visibility = PrivateScope(records: records)
        for record in records where !record.isDirectory && record.byteCount == Int64(size) && visibility.contains(record) == isPrivate {
            guard let stored = try? SharedInbox.fileURL(for: record) else { continue }
            if FileManager.default.contentsEqual(atPath: stored.path, andPath: snapshot.path) {
                return Result(id: record.id, alreadyPresent: true)
            }
        }
        let record = try SharedInbox.importTemporaryFile(at: snapshot, originalFilename: filename,
                                                        contentTypeIdentifier: UTType.mpeg4Movie.identifier, isPrivate: isPrivate)
        return Result(id: record.id, alreadyPresent: false)
    }

    private enum ImportError: LocalizedError {
        case invalidVideo
        var errorDescription: String? { "영상 트랙이 있는 완성 MP4를 선택해 주세요." }
    }
}
