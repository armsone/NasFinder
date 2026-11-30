import SwiftUI

struct MovieProjectGroup: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    let isPrivate: Bool
    var projectIDs: Set<UUID>
}

/// A group owns names and references only. Editing or deleting it never opens a project's media directory.
@MainActor
final class MovieProjectGroupStore: ObservableObject {
    static let shared = MovieProjectGroupStore()
    @Published private(set) var groups: [MovieProjectGroup] = []
    @Published var error: String?
    private let file: URL
    private var readable = true

    nonisolated static var defaultFile: URL {
        #if targetEnvironment(macCatalyst)
        URL.applicationSupportDirectory.appending(path: "com.armsone.nasfinder/MovieProjectGroups/groups.json")
        #else
        URL.applicationSupportDirectory.appendingPathComponent("MovieProjectGroups.json")
        #endif
    }

    init(file: URL = MovieProjectGroupStore.defaultFile) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { groups = try JSONDecoder().decode([MovieProjectGroup].self, from: Data(contentsOf: file)) }
        catch { readable = false; self.error = "작품 모음을 읽지 못했습니다. 기존 모음 파일을 보존했습니다." }
    }

    func create(_ name: String, isPrivate: Bool) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        write(groups + [MovieProjectGroup(id: UUID(), name: title, isPrivate: isPrivate, projectIDs: [])])
    }

    func rename(_ id: UUID, name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        update(id) { $0.name = title }
    }

    func set(_ projectID: UUID, in groupID: UUID, included: Bool) {
        update(groupID) {
            if included { $0.projectIDs.insert(projectID) } else { $0.projectIDs.remove(projectID) }
        }
    }

    func dissolve(_ id: UUID) { write(groups.filter { $0.id != id }) }

    private func update(_ id: UUID, change: (inout MovieProjectGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        var next = groups
        change(&next[index])
        write(next)
    }

    private func write(_ next: [MovieProjectGroup]) {
        guard readable else { error = "기존 작품 모음 파일을 읽을 수 없어 변경을 저장할 수 없습니다."; return }
        do {
            #if targetEnvironment(macCatalyst)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let options: Data.WritingOptions = .atomic
            #else
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let options: Data.WritingOptions = [.atomic, .completeFileProtection]
            #endif
            try JSONEncoder().encode(next).write(to: file, options: options)
            groups = next
        } catch { self.error = "작품 모음을 저장하지 못했습니다. " + error.localizedDescription }
    }
}

struct MovieProjectGroupsView: View {
    let onResume: (TrailerDraftEntry) -> Void
    @ObservedObject private var store = MovieProjectGroupStore.shared
    @ObservedObject private var drafts = TrailerDraftStore.shared
    @ObservedObject private var privacy = PrivacyMode.shared
    @State private var search = ""
    @State private var editingName = false
    @State private var renameID: UUID?
    @State private var name = ""
    @State private var removing: MovieProjectGroup?

    var body: some View {
        List {
            ForEach(store.groups.filter { group in
                (!group.isPrivate || privacy.isActive) && (search.isEmpty || group.name.localizedCaseInsensitiveContains(search)
                    || drafts.entries.contains { group.projectIDs.contains($0.id) && $0.title.localizedCaseInsensitiveContains(search) })
            }) { group in
                NavigationLink {
                    MovieProjectGroupDetail(id: group.id, onResume: onResume)
                } label: {
                    Label {
                        Text(group.name)
                        Text("작품 " + String(drafts.entries.filter { group.projectIDs.contains($0.id) }.count) + "개")
                            .font(.caption).foregroundStyle(.secondary)
                    } icon: { Image(systemName: "folder").foregroundStyle(MoviePalette.teal) }
                }
                .contextMenu {
                    Button("이름 변경", systemImage: "pencil") { renameID = group.id; name = group.name; editingName = true }
                    Button("모음 해제", systemImage: "folder.badge.minus", role: .destructive) { removing = group }
                }
            }
            Button("새 모음", systemImage: "folder.badge.plus") { renameID = nil; name = ""; editingName = true }
        }
        .navigationTitle("작품 모음").toolbar(.visible, for: .navigationBar)
        .searchable(text: $search, prompt: "모음 또는 작품 이름")
        .alert(renameID == nil ? "새 작품 모음" : "모음 이름 변경", isPresented: $editingName) {
            TextField("모음 이름", text: $name)
            Button("저장") {
                if let renameID { store.rename(renameID, name: name) } else { store.create(name, isPrivate: privacy.isActive) }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog("모음을 해제할까요?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("모음 해제", role: .destructive) { if let removing { store.dissolve(removing.id) }; removing = nil }
            Button("취소", role: .cancel) {}
        } message: { Text("이 모음에 담긴 작품은 편집본에 남습니다.") }
        .alert("작품 모음", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("확인") { store.error = nil }
        } message: { Text(store.error ?? "") }
    }
}

private struct MovieProjectGroupDetail: View {
    let id: UUID
    let onResume: (TrailerDraftEntry) -> Void
    @ObservedObject private var store = MovieProjectGroupStore.shared
    @ObservedObject private var drafts = TrailerDraftStore.shared
    @ObservedObject private var privacy = PrivacyMode.shared
    @State private var selecting = false
    @State private var search = ""

    var body: some View {
        if let group = store.groups.first(where: { $0.id == id && (!$0.isPrivate || privacy.isActive) }) {
            List {
                Button(selecting ? "선택 마치기" : "작품 담기·빼기", systemImage: selecting ? "checkmark" : "square.stack.3d.up.badge.plus") {
                    selecting.toggle()
                }
                ForEach(drafts.entries.filter { entry in
                    (selecting || group.projectIDs.contains(entry.id)) && (search.isEmpty || entry.title.localizedCaseInsensitiveContains(search))
                }) { entry in
                    Button {
                        if selecting { store.set(entry.id, in: id, included: !group.projectIDs.contains(entry.id)) }
                        else { onResume(entry) }
                    } label: {
                        HStack {
                            Text(entry.title).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: selecting ? (group.projectIDs.contains(entry.id) ? "checkmark.circle.fill" : "circle") : "chevron.right")
                                .foregroundStyle(MoviePalette.teal)
                        }
                    }.accessibilityValue(selecting ? (group.projectIDs.contains(entry.id) ? "담김" : "담기 안 함") : "편집 열기")
                }
            }.navigationTitle(group.name).searchable(text: $search, prompt: "작품 이름")
        }
    }
}
