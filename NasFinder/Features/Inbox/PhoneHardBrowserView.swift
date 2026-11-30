import SwiftUI

/// PhoneHard opened from the dashboard: the same browser a network connection opens,
/// over the files stored on this device. Only what belongs to PhoneHard alone is kept
/// here: a file another app handed over is shown once, and files the web server took in
/// reach the list.
struct PhoneHardBrowserView: View {
    @EnvironmentObject private var inboxStore: SharedInboxStore
    @EnvironmentObject private var webHardController: WebHardServerController
    @State private var previewItem: RemoteFileItem?

    var body: some View {
        FileBrowserView(
            connection: LocalInboxFileService.phoneHardConnection,
            path: LocalInboxFileService.rootPath,
            service: LocalInboxFileService(),
            title: LocalInboxFileService.phoneHardConnection.name
        )
        .task {
            inboxStore.reload()
            openPendingPreviewIfNeeded()
        }
        .onChange(of: inboxStore.pendingPreviewRecordID) { _, _ in
            openPendingPreviewIfNeeded()
        }
        .onChange(of: webHardController.thumbnailGeneration) { _, _ in
            inboxStore.reload()
        }
        .fullScreenCover(item: $previewItem) { item in
            RemotePreviewView(
                item: item,
                sequentialItems: [item],
                service: LocalInboxFileService()
            )
        }
    }

    private func openPendingPreviewIfNeeded() {
        guard let recordID = inboxStore.consumePendingPreviewRecordID(),
              let record = inboxStore.records.first(where: { $0.id == recordID }),
              !record.isDirectory else { return }
        previewItem = LocalInboxFileService.browserItem(for: record)
    }
}

/// Resolve the saved record again so moves and privacy changes are respected while the editor stays open.
struct SavedMovieFolderSheet: View {
    let recordID: UUID
    @EnvironmentObject private var inboxStore: SharedInboxStore
    @Environment(\.dismiss) private var dismiss
    @State private var preview: RemoteFileItem?
    @State private var missingSavedMovie = false

    var body: some View {
        #if targetEnvironment(macCatalyst)
        if let preview {
            savedMoviePreview(preview)
                .onChange(of: inboxStore.records) { _, records in
                    if !records.contains(where: { $0.id == recordID }) { self.preview = nil }
                }
        } else {
            savedFolder
        }
        #else
        savedFolder.fullScreenCover(item: $preview, content: savedMoviePreview)
        #endif
    }

    private func savedMoviePreview(_ item: RemoteFileItem) -> some View {
        RemotePreviewView(item: item, sequentialItems: [item], service: LocalInboxFileService(), onClose: { preview = nil })
    }

    private var savedFolder: some View {
        NavigationStack {
            if let record = inboxStore.records.first(where: { $0.id == recordID }) {
                let item = LocalInboxFileService.browserItem(for: record)
                let parent = (item.path as NSString).deletingLastPathComponent
                let folder = LocalInboxFileService.storedPath(forBrowserPath: parent)
                let title = inboxStore.records.first(where: { $0.storedFilename == folder })?.originalFilename ?? "폰하드"
                FileBrowserView(
                    connection: LocalInboxFileService.phoneHardConnection, path: parent,
                    service: LocalInboxFileService(),
                    title: title,
                    returnToDashboardAction: { dismiss() }
                )
                .id(parent)
                .safeAreaInset(edge: .bottom) {
                    ViewThatFits(in: .horizontal) {
                        HStack { returnButton; Spacer(); playButton }
                        VStack { returnButton; playButton }
                    }
                    .padding(.horizontal).background(.bar)
                }
            } else {
                ContentUnavailableView {
                    Label("저장한 영상을 열 수 없습니다", systemImage: "folder.badge.questionmark")
                } actions: { returnButton }
            }
        }
        .task { inboxStore.reload() }
        .onChange(of: inboxStore.records) { _, records in
            if !records.contains(where: { $0.id == recordID }) { preview = nil }
        }
        .alert("저장한 영상을 열 수 없습니다", isPresented: $missingSavedMovie) {
            Button("확인", role: .cancel) {}
        }
    }

    private var returnButton: some View {
        Button("편집으로 돌아가기", systemImage: "chevron.backward") { dismiss() }
            .frame(minHeight: 44)
    }

    private var playButton: some View {
        Button("저장한 영상 재생", systemImage: "play.fill") {
            inboxStore.reload()
            guard inboxStore.errorMessage == nil, let current = inboxStore.records.first(where: { $0.id == recordID }) else {
                missingSavedMovie = true
                return
            }
            preview = LocalInboxFileService.browserItem(for: current)
        }.frame(minHeight: 44)
    }
}
