import AVFoundation
import ImageIO
import QuickLook
import SwiftUI
import UIKit

enum RemotePreviewInteractionPolicy {
    static let controlsAutoHideDelay: Duration = .milliseconds(2_500)

    static func shouldTogglePlaybackOnSingleTap(controlsAreVisible: Bool) -> Bool {
        controlsAreVisible
    }

    static func controlsOpacity(
        controlsAreVisible: Bool,
        isPhoto: Bool,
        isPlaying: Bool
    ) -> Double {
        controlsAreVisible ? 1 : 0
    }

    static func controlsAcceptInput(
        controlsAreVisible: Bool,
        isPhoto: Bool,
        isPlaying: Bool
    ) -> Bool {
        controlsAreVisible
    }

    static func slideshowProgress(
        startedAt: Date?,
        intervalSeconds: Int,
        now: Date
    ) -> CGFloat {
        guard let startedAt, intervalSeconds > 0 else { return 0 }
        let elapsed = max(now.timeIntervalSince(startedAt), 0)
        return min(max(elapsed / Double(intervalSeconds), 0), 1)
    }
}

enum RemotePreviewVerticalDragMode: Equatable {
    case volume
    case dismiss

    static func resolve(
        existing: Self?,
        verticalTranslation: CGFloat
    ) -> Self {
        existing ?? (verticalTranslation < 0 ? .volume : .dismiss)
    }
}

enum RemoteVideoPlaybackSource: Equatable {
    case partial
    case completeFile

    var title: String {
        switch self {
        case .partial: "부분 재생"
        case .completeFile: "전체 파일"
        }
    }
}

struct RemotePreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var viewModel: RemotePreviewViewModel
    @StateObject private var shareCoordinator = PreviewShareCoordinator()
    @State private var videoDragAxis: PreviewDragAxis?
    @State private var videoVerticalOffset: CGFloat = 0
    @State private var areControlsVisible = true
    @State private var controlsHideTask: Task<Void, Never>?
    @State private var videoZoomScale: CGFloat = 1
    @State private var videoMagnificationStartScale: CGFloat = 1
    @State private var videoZoomOffset = CGSize.zero
    @State private var videoPanStartOffset = CGSize.zero
    @State private var videoDragVolume: Float?
    @State private var volumeDragStart: Float?
    @State private var videoVerticalDragMode: RemotePreviewVerticalDragMode?
    @State private var systemVolumeSlider: UISlider?
#if targetEnvironment(macCatalyst)
    @State private var macPlayerVolume: Float = 1.0
    @State private var volumeHUDDismissTask: Task<Void, Never>?
#endif
    @State private var screenAwakeActivityID = UUID()
    @State private var resumeAfterSuspension = false
    @State private var handedToPlayerChooser = false
    private let accessoryControls: AnyView?
    private let onClose: (() -> Void)?
    private let onCurrentItemChanged: ((RemoteFileItem) -> Void)?
    private let playbackSuspended: Bool
    /// 바뀔 때마다 지금 위치에서 멈춘다. 다시 재생하지 않는다(영상 편집기의 전체 화면 전환).
    private let pauseRequest: Int
    /// 영상 편집기 안의 작은 미리보기. 편집기에 이미 있는 닫기·제목은 빼고 재생/일시 정지·위치·
    /// 전체 화면·공유만 실제 영상 칸 안에 둔다. 기본값(false)은 기존 전체 컨트롤이다.
    private let editorCompact: Bool
    /// 영상 편집기 타임라인이 위치를 읽고 탐색을 요청하는 다리(없으면 기존 동작 그대로).
    private let timelineBridge: TrailerTimelineBridge?
    private let isExternallyOwnedModel: Bool

    init(
        item: RemoteFileItem,
        sequentialItems: [RemoteFileItem],
        service: any RemoteFileService,
        accessoryControls: AnyView? = nil,
        onClose: (() -> Void)? = nil,
        playbackSuspended: Bool = false,
        initiallyPaused: Bool = false,
        pauseRequest: Int = 0,
        editorCompact: Bool = false,
        timelineBridge: TrailerTimelineBridge? = nil,
        onCurrentItemChanged: ((RemoteFileItem) -> Void)? = nil,
        retainedViewModel: RemotePreviewViewModel? = nil
    ) {
        self.accessoryControls = accessoryControls
        self.onClose = onClose
        self.onCurrentItemChanged = onCurrentItemChanged
        self.playbackSuspended = playbackSuspended
        self.pauseRequest = pauseRequest
        self.editorCompact = editorCompact
        self.timelineBridge = timelineBridge
        self.isExternallyOwnedModel = retainedViewModel != nil
        let orderedItems: [RemoteFileItem]
        if item.isImage || item.isVideo {
            let mediaItems = sequentialItems.filter { $0.isImage || $0.isVideo }
            orderedItems = mediaItems.contains(where: { $0.id == item.id })
                ? mediaItems
                : [item]
        } else {
            orderedItems = [item]
        }

        if let retained = retainedViewModel {
            _viewModel = StateObject(wrappedValue: retained)
        } else {
            _viewModel = StateObject(wrappedValue: {
                let model = RemotePreviewViewModel(
                    items: orderedItems,
                    relatedItems: sequentialItems,
                    initialItemID: item.id,
                    service: service
                )
                // 재생기를 붙이기 전에 멈춤 상태로 두면 첫 화면에서 스스로 재생하지 않는다.
                if initiallyPaused { model.pauseForLifecycle() }
                return model
            }())
        }
    }

    private var isRunningOnMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        ProcessInfo.processInfo.isiOSAppOnMac
        #endif
    }

    private var isEditorPreview: Bool {
        editorCompact || timelineBridge != nil
    }

    var body: some View {
        mediaContent.modifier(PreserveMediaNavigation())
    }

    private var mediaContent: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()

                previewContent(in: geometry)
                    .id(viewModel.currentItem.id)
                    .transition(.opacity)

                previewChrome(
                    safeAreaInsets: geometry.safeAreaInsets,
                    viewportSize: geometry.size
                )

                if viewModel.currentItem.isImage, viewModel.isPlaying {
                    photoSlideshowEdgeControls(safeAreaInsets: geometry.safeAreaInsets)
                    photoSlideshowProgress
                }

                if let seekText = viewModel.seekHUDText {
                    seekHUD(text: seekText)
                        .transition(.scale.combined(with: .opacity))
                }

                if let volume = videoDragVolume {
                    #if targetEnvironment(macCatalyst)
                    volumeHUD(volume)
                        .transition(.scale.combined(with: .opacity))
                        .allowsHitTesting(false)
                    #else
                    volumeHUD(volume)
                        .transition(.scale.combined(with: .opacity))
                    #endif
                }
            }
            .animation(.easeInOut(duration: 0.18), value: viewModel.currentItem.id)
        }
        .background(Color.black.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            resetVideoTransform()
            revealControls()
            updateScreenAwakeActivity()
            if accessoryControls != nil { refreshPausedPositionSoon() }
#if targetEnvironment(macCatalyst)
            if let bridge = timelineBridge {
                macPlayerVolume = bridge.masterVolume
            }
            if let player = viewModel.player {
                player.volume = macPlayerVolume
            }
#endif
        }
        .task(id: viewModel.currentItem.id) {
            // 영상 편집기 안에서 같은 미리보기가 다시 나타나거나 외부에서 유지된 모델이면 이미 있는 재생기와 위치를 그대로 쓴다.
            if (isExternallyOwnedModel || accessoryControls != nil), viewModel.hasVideoPlayer, viewModel.errorMessage == nil { return }
            await viewModel.loadCurrentItem()
        }
        .task(id: timelineBridge != nil) {
            guard let bridge = timelineBridge else { return }
            let token = UUID()
            bridge.owner = token
#if targetEnvironment(macCatalyst)
            macPlayerVolume = bridge.masterVolume
            viewModel.player?.volume = bridge.masterVolume
#endif
            bridge.pauseHandler = { [weak viewModel] in
                guard bridge.owner == token else { return }
                if let viewModel, viewModel.isPlaying { viewModel.togglePlayback() }
            }
            bridge.seekHandler = { [weak viewModel] seconds in
                guard bridge.owner == token else { return }
                viewModel?.seekVideo(to: seconds)
            }
            bridge.playHandler = { [weak viewModel] in
                guard bridge.owner == token else { return }
                if let viewModel, !viewModel.isPlaying { viewModel.togglePlayback() }
            }
            while !Task.isCancelled {
                guard bridge.owner == token else { break }
                if let snapshot = viewModel.timelineSnapshot() {
                    if !bridge.hasPlayer { bridge.hasPlayer = true }
                    if abs(bridge.currentSeconds - snapshot.current) > 0.01 { bridge.currentSeconds = snapshot.current }
                    if abs(bridge.durationSeconds - snapshot.duration) > 0.01 { bridge.durationSeconds = snapshot.duration }
                } else if bridge.hasPlayer {
                    bridge.hasPlayer = false
                }
                if bridge.isPlaying != viewModel.isPlaying { bridge.isPlaying = viewModel.isPlaying }
                try? await Task.sleep(for: .milliseconds(50))
            }
            bridge.detach(ifOwner: token)
        }
        .onChange(of: pauseRequest) { _, _ in
            resumeAfterSuspension = false
            viewModel.pauseForLifecycle()
            refreshPausedPositionSoon()
        }
        .onChange(of: playbackSuspended) { _, suspended in
            if suspended {
                resumeAfterSuspension = viewModel.isPlaying
                viewModel.pauseForLifecycle()
            } else {
                resumeSuspendedPlaybackIfReady()
            }
        }
        .onChange(of: viewModel.hasVideoPlayer) { _, _ in
            resumeSuspendedPlaybackIfReady()
#if targetEnvironment(macCatalyst)
            if let player = viewModel.player {
                player.volume = macPlayerVolume
            }
#endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                viewModel.pauseForLifecycle()
            }
        }
        .onChange(of: viewModel.isPlaying) { _, isPlaying in
            updateScreenAwakeActivity()
            if isPlaying {
                revealControls()
            } else {
                controlsHideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.2)) {
                    areControlsVisible = true
                }
            }
        }
        .onChange(of: viewModel.image != nil) { _, isLoaded in
            if isLoaded, viewModel.currentItem.isImage, viewModel.isPlaying {
                revealControls()
            }
        }
        .onChange(of: viewModel.errorMessage) { _, _ in
            handOffUnplayableVideoIfNeeded()
        }
        .onAppear {
            onCurrentItemChanged?(viewModel.currentItem)
        }
        .onChange(of: viewModel.currentItem.id) { _, _ in
            resetVideoTransform()
            revealControls()
            updateScreenAwakeActivity()
            onCurrentItemChanged?(viewModel.currentItem)
#if targetEnvironment(macCatalyst)
            if let player = viewModel.player {
                player.volume = macPlayerVolume
            }
#endif
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.didEnterBackgroundNotification
            )
        ) { _ in
            viewModel.pauseForLifecycle()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: AVPlayerItem.didPlayToEndTimeNotification
            )
        ) { notification in
            guard let endedItem = notification.object as? AVPlayerItem,
                  endedItem === viewModel.player?.currentItem else { return }
            viewModel.videoDidFinish()
        }
        .onDisappear {
            controlsHideTask?.cancel()
            ScreenAwakeController.shared.finishActivity(screenAwakeActivityID)
            if !isExternallyOwnedModel {
                viewModel.tearDown()
            }
            shareCoordinator.cancelAndCleanUp()
        }
        .sheet(
            item: $shareCoordinator.preparedShare,
            onDismiss: shareCoordinator.shareSheetDidDismiss
        ) { prepared in
            PreviewActivityView(fileURL: prepared.fileURL)
        }
        .alert("파일을 열 수 없습니다", isPresented: shareErrorBinding) {
            Button("확인", role: .cancel) {
                shareCoordinator.errorMessage = nil
            }
        } message: {
            Text(shareCoordinator.errorMessage ?? "")
        }
    }

    /// 전체 화면 전환으로 시간 표시가 새로 붙은 뒤, 멈춘 자리를 다시 찾아가 화면과 시간 표시가
    /// 그 위치를 받게 한다. 재생은 시작하지 않는다.
    private func refreshPausedPositionSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            viewModel.refreshPausedPosition()
        }
    }

    private var previewCloseLabel: some View {
        Label("닫기", systemImage: "xmark")
            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 9).frame(minHeight: 44)
            .background(.black.opacity(0.45), in: Capsule())
    }

    private func updateScreenAwakeActivity() {
        if viewModel.isPlaying
            && (viewModel.currentItem.isImage || viewModel.currentItem.isVideo) {
            ScreenAwakeController.shared.beginActivity(screenAwakeActivityID)
        } else {
            ScreenAwakeController.shared.finishActivity(screenAwakeActivityID)
        }
    }

    @ViewBuilder
    private func previewContent(in geometry: GeometryProxy) -> some View {
        switch RemotePreviewContentKind.resolve(
            isImage: viewModel.currentItem.isImage,
            isVideo: viewModel.currentItem.isPlayerMedia,
            hasImage: viewModel.image != nil,
            hasPlayer: viewModel.hasVideoPlayer,
            hasLocalURL: viewModel.localURL != nil,
            hasError: viewModel.errorMessage != nil
        ) {
        case .error:
            if isRunningOnMac, viewModel.currentItem.isPlayerMedia {
                // Mac: 재생할 수 없는 영상은 이 오류 화면을 남기지 않는다. 미리보기를 닫고 별도 선택창을 띄운다.
                Color.black
            } else if let errorMessage = viewModel.errorMessage {
                ContentUnavailableView {
                    Label(
                        "미리보기를 열 수 없습니다",
                        interfaceSystemImage: "exclamationmark.triangle"
                    )
                } description: {
                    Text(errorMessage)
                } actions: {
                    previewErrorActions
                }
                .foregroundStyle(.white)
            } else {
                remoteLoadingView
            }
        case .image:
            if let image = viewModel.image {
                ZoomableMediaImageView(
                    image: image,
                    onDismiss: { closePreview() },
                    onNavigate: { offset in
                        viewModel.navigateImage(by: offset, autoplay: viewModel.isPlaying)
                    },
                    onSingleTap: {
                        if isEditorPreview {
                            viewModel.togglePlayback()
                        }
                        revealControls()
                    },
                    onDoubleTap: {
                        guard viewModel.currentItem.isImage else { return }
                        if viewModel.imageCount > 1 {
                            viewModel.togglePlayback()
                        }
                        revealControls()
                    }
                )
            } else {
                remoteLoadingView
            }
        case .video:
            if viewModel.hasVideoPlayer {
                ZStack {
#if !targetEnvironment(macCatalyst)
                    SharedSystemVolumeView { slider in
                        systemVolumeSlider = slider
                    }
                    .frame(width: ui(1), height: ui(1))
                    .opacity(0.001)
                    .allowsHitTesting(false)
#endif

                    videoPlayerSurface
                        .background(Color.black)
                        .scaleEffect(videoZoomScale)
                        .offset(videoZoomOffset)
                        .offset(y: videoVerticalOffset)
                        .opacity(videoDismissOpacity)
                        .overlay {
#if targetEnvironment(macCatalyst)
                            RemoteVideoTapSurface(
                                onSingleTap: handleVideoSingleTap,
                                onDoubleTap: handleVideoDoubleTap,
                                onScrollVolume: { dy in
                                    handleMacVideoVolumeScroll(deltaY: dy)
                                }
                            )
                            .simultaneousGesture(videoDragGesture(in: geometry.size))
                            .simultaneousGesture(videoMagnificationGesture(in: geometry.size))
#else
                            RemoteVideoTapSurface(
                                onSingleTap: handleVideoSingleTap,
                                onDoubleTap: handleVideoDoubleTap
                            )
                                .simultaneousGesture(videoDragGesture(in: geometry.size))
                                .simultaneousGesture(videoMagnificationGesture(in: geometry.size))
#endif
                        }
                        .accessibilityLabel("공용 동영상 플레이어")
                        .accessibilityHint(
                            "컨트롤이 숨겨졌을 때 한 번 탭하면 컨트롤을 표시하고, 표시된 상태에서는 재생하거나 일시 정지합니다. 두 번 탭하면 화면 크기를 초기화합니다."
                        )

                    if !areControlsVisible {
                        videoMiniProgressLine
                            .frame(height: ui(2))
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .allowsHitTesting(false)
                    }

                    if viewModel.isPreparingVideo {
                        remoteLoadingView
                            .allowsHitTesting(false)
                    }
                }
            } else {
                remoteLoadingView
            }
        case .quickLook:
            if let url = viewModel.localURL {
                QuickLookPreview(url: url)
            } else {
                remoteLoadingView
            }
        case .loading:
            remoteLoadingView
        }
    }

    /// Retry and close sit side by side and stack on narrow widths.
    private var previewErrorActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ui(10)) { previewErrorButtons }
            VStack(spacing: ui(10)) { previewErrorButtons }
        }
    }

    @ViewBuilder
    private var previewErrorButtons: some View {
        Button("다시 시도") {
            Task { await viewModel.retryCurrentItem() }
        }
        .buttonStyle(PorcelainProminentButtonStyle())

        // iPhone·iPad: 이 앱(및 VLC 호환 재생)으로도 못 여는 영상은 시스템 공유 시트로 다른 앱에 넘길 수 있다.
        // 전체 파일을 이 앱이 임시로 받아 파일 자체만 넘기며 NAS 로그인 세션·비밀번호는 어떤 앱에도 보내지 않는다.
        // 시트를 닫거나 미리보기를 떠나면 `cancelAndCleanUp`/`shareSheetDidDismiss`가 임시 사본을 지운다.
        if viewModel.currentItem.isPlayerMedia {
            Button(shareCoordinator.isPreparing ? "준비 중…" : "다른 앱으로 열기·공유") { shareCurrentItem() }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(shareCoordinator.isPreparing)
                .accessibilityHint("영상 파일을 내려받아 시스템 공유 시트를 엽니다.")
        }

        Button("닫기") { closePreview() }
            .buttonStyle(.bordered)
            .tint(.white)
            .keyboardShortcut(.cancelAction)
            .accessibilityHint("미리보기를 닫고 목록으로 돌아갑니다.")
    }

    /// Mac: a video this player cannot play closes this preview (black screen and error view included)
    /// and the separate player chooser opens outside it. Every failure path (first prepare, audio-only
    /// decode failure, streaming or runtime failure) ends in `viewModel.errorMessage`, so this is the one hook.
    private func handOffUnplayableVideoIfNeeded() {
        guard isRunningOnMac, !handedToPlayerChooser,
              viewModel.errorMessage != nil, viewModel.currentItem.isPlayerMedia else { return }
        handedToPlayerChooser = true
        let request = ExternalPlayerRequest(
            item: viewModel.currentItem,
            service: viewModel.playbackService,
            localFileURL: viewModel.existingLocalFileURL
        )
        viewModel.tearDown()
        closePreview()
        ExternalPlayerChooserPresenter.shared.present(request)
    }

    @ViewBuilder
    private var videoPlayerSurface: some View {
        if let compatibilityPlayer = viewModel.compatibilityPlayer {
            CompatibilityVideoPlayerSurface(player: compatibilityPlayer)
                .aspectRatio(contentMode: viewModel.videoAspect == .fill ? .fill : .fit)
        } else if let player = viewModel.player {
            SharedVideoPlayerSurface(
                player: player,
                videoGravity: viewModel.videoAspect.videoGravity
            )
        }
    }

    @ViewBuilder
    private var videoMiniProgressLine: some View {
        if let compatibilityPlayer = viewModel.compatibilityPlayer {
            CompatibilityVideoMiniProgressLine(player: compatibilityPlayer)
        } else if let player = viewModel.player {
            SharedVideoMiniProgressLine(player: player)
        }
    }

    private var remoteLoadingView: some View {
        VStack(spacing: ui(14)) {
            if let progress = viewModel.downloadProgress {
                if let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction)
                        .tint(.white)
                        .frame(maxWidth: ui(260))
                } else {
                    ProgressView()
                        .tint(.white)
                }
                Text(downloadProgressDescription(progress))
                    .font(.ui(.caption).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
            } else {
                ProgressView()
                    .tint(.white)
                if viewModel.streamedVideoByteCount > 0 {
                    Text(
                        "부분 재생 • \(ByteCountFormatter.string(fromByteCount: viewModel.streamedVideoByteCount, countStyle: .file)) 수신"
                    )
                    .font(.ui(.caption).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
                }
            }

            Text(remoteLoadingDescription)
            .foregroundStyle(.white.opacity(0.7))
        }
        .padding(.horizontal, ui(28))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var remoteLoadingDescription: String {
        guard viewModel.currentItem.isVideo else {
            return "원격 파일을 내려받는 중…"
        }
        switch viewModel.videoPlaybackSource {
        case .partial:
            return "부분 데이터로 재생을 준비하는 중…"
        case .completeFile:
            return "전체 파일을 내려받는 중…"
        case nil:
            return "영상을 준비하는 중…"
        }
    }

    private func downloadProgressDescription(_ progress: RemoteDownloadProgress) -> String {
        let completed = ByteCountFormatter.string(
            fromByteCount: progress.completedByteCount,
            countStyle: .file
        )
        guard let total = progress.totalByteCount, total > 0 else {
            return "\(completed) 내려받음"
        }
        let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        let percent = progress.fractionCompleted.map { Int(($0 * 100).rounded()) } ?? 0
        return "\(completed) / \(totalText) • \(percent)%"
    }

    private func previewChrome(
        safeAreaInsets: EdgeInsets,
        viewportSize: CGSize
    ) -> some View {
        // Embedded in the trailer editor the host already places this view inside the safe
        // area, so the chrome stays within the frame it is given instead of growing past it
        // by the container insets (which pushed the bottom transport out of the window).
        let isEmbedded = accessoryControls != nil
        let insets = isEmbedded ? EdgeInsets() : safeAreaInsets
        let horizontalPadding = isEmbedded
            ? (viewportSize.width < ui(380) ? ui(8) : ui(12))
            : max(max(insets.leading, insets.trailing), ui(8)) + ui(8)
        let availableWidth = max(viewportSize.width - horizontalPadding * 2, 0)
        let isCompactHeight = isEmbedded || viewportSize.height < ui(320)

        return Group {
            if editorCompact {
                editorCompactChrome(viewportSize: viewportSize)
            } else {
                VStack(spacing: 0) {
                    topBar(
                        availableWidth: availableWidth,
                        showsPosition: viewportSize.width <= viewportSize.height
                    )
                    .padding(.top, isEmbedded ? ui(8) : max(insets.top, ui(8)) + ui(8))

                    Spacer(minLength: isCompactHeight ? ui(6) : ui(72))

                    if viewModel.currentItem.isImage || viewModel.currentItem.isPlayerMedia {
                        bottomControls(availableWidth: availableWidth)
                            .padding(.bottom, isEmbedded ? ui(8) : max(insets.bottom, ui(8)) + ui(10))
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .ignoresSafeArea(edges: isEmbedded ? [] : .all)
            }
        }
        .opacity(
            requiresAlwaysVisibleChrome
                ? 1
                : RemotePreviewInteractionPolicy.controlsOpacity(
                    controlsAreVisible: areControlsVisible,
                    isPhoto: viewModel.currentItem.isImage,
                    isPlaying: viewModel.isPlaying
                )
        )
        .allowsHitTesting(
            requiresAlwaysVisibleChrome
                ? true
                : RemotePreviewInteractionPolicy.controlsAcceptInput(
                    controlsAreVisible: areControlsVisible,
                    isPhoto: viewModel.currentItem.isImage,
                    isPlaying: viewModel.isPlaying
                )
        )
        .animation(.easeInOut(duration: 0.2), value: areControlsVisible)
    }

    /// 편집기 안의 작은 미리보기 컨트롤. 위에 전체 화면·공유, 아래에 재생/일시 정지와 위치를 두고,
    /// 낮고 넓은 칸에서는 한 줄로 모은다. 좁은 칸(9:16 출력 등)에서는 재생 버튼 아래에 위치 줄을
    /// 전체 폭으로 두고, 더 좁거나 낮으면 공유·위치 줄을 접는다(전체 화면에 공유와 탐색이 있다).
    /// 버튼은 기존 44pt 원형 그대로다.
    private func editorCompactChrome(viewportSize: CGSize) -> some View {
        let width = viewportSize.width
        let height = viewportSize.height
        let rowFitsProgress = width >= ui(280)
        let oneRow = height < ui(150) && (rowFitsProgress || height < ui(104))
        let stacksTransport = width < ui(220)
        let showsShare = oneRow
            ? (rowFitsProgress || width >= ui(156))
            : width >= ui(106)
        return VStack(spacing: 0) {
            if oneRow {
                Spacer(minLength: 0)
                HStack(spacing: ui(6)) {
                    transportControls
                    if rowFitsProgress {
                        editorCompactProgress(showsTime: width >= ui(320))
                    } else {
                        Spacer(minLength: 0)
                    }
                    editorCompactActions(showsShare: showsShare)
                }
            } else {
                HStack(spacing: ui(6)) {
                    Spacer(minLength: 0)
                    editorCompactActions(showsShare: showsShare)
                }
                Spacer(minLength: ui(4))
                if stacksTransport {
                    VStack(alignment: .leading, spacing: ui(6)) {
                        transportControls
                        if height >= ui(160) {
                            editorCompactProgress(showsTime: true)
                        }
                    }
                } else {
                    HStack(alignment: .bottom, spacing: ui(6)) {
                        transportControls
                        editorCompactProgress(showsTime: true)
                    }
                }
            }
        }
        .padding(ui(6))
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.45), radius: 5, y: 2)
    }

    private func editorCompactActions(showsShare: Bool) -> some View {
        HStack(spacing: ui(6)) {
            if let accessoryControls {
                accessoryControls
            }
            if showsShare {
                Button { shareCurrentItem() } label: {
                    SharedPlayerCircleLabel(systemImage: "square.and.arrow.up")
                }
                .disabled(playbackSuspended || shareCoordinator.isPreparing || viewModel.isPreparingExternalPlayback)
                .accessibilityLabel("현재 파일 공유")
            }
        }
    }

    @ViewBuilder
    private func editorCompactProgress(showsTime: Bool) -> some View {
        if viewModel.compatibilityPlayer == nil, let player = viewModel.player {
            EditorCompactVideoProgress(player: player, showsTime: showsTime)
                .frame(maxWidth: .infinity)
        } else if viewModel.hasVideoPlayer {
            videoProgressBar(compact: true)
                .frame(maxWidth: .infinity)
        } else {
            Spacer(minLength: 0)
        }
    }

    private func photoSlideshowEdgeControls(safeAreaInsets: EdgeInsets) -> some View {
        HStack {
            photoSlideshowEdgeButton(
                systemImage: "chevron.left",
                accessibilityLabel: "이전 사진"
            ) {
                viewModel.navigateImage(by: -1, autoplay: viewModel.isPlaying)
            }

            Spacer()

            photoSlideshowEdgeButton(
                systemImage: "chevron.right",
                accessibilityLabel: "다음 사진"
            ) {
                viewModel.navigateImage(by: 1, autoplay: viewModel.isPlaying)
            }
        }
        .padding(.horizontal, max(max(safeAreaInsets.leading, safeAreaInsets.trailing), ui(12)) + ui(10))
        .padding(.bottom, max(safeAreaInsets.bottom, ui(8)) + ui(72))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .opacity(areControlsVisible ? 1 : 0)
        .allowsHitTesting(areControlsVisible)
        .ignoresSafeArea()
    }

    private func photoSlideshowEdgeButton(
        systemImage: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(interfaceSystemName: systemImage, pointSize: ui(20))
                .font(.system(size: ui(20), weight: .semibold))
                .foregroundStyle(.white.opacity(0.86))
                .frame(width: ui(44), height: ui(44))
                .background(.black.opacity(0.28), in: Circle())
                .overlay {
                    Circle().stroke(.white.opacity(0.18), lineWidth: 0.75)
                }
                .frame(minWidth: ui(48), minHeight: ui(48))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var photoSlideshowProgress: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !viewModel.isPlaying)) { context in
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.black)
                    Rectangle()
                        .fill(.white)
                        .frame(
                            width: geometry.size.width
                                * viewModel.photoAdvanceProgress(at: context.date)
                        )
                }
            }
        }
        .frame(height: ui(2))
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var isAccessibilityTouchExplorationActive: Bool {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    }

    /// Music is neither an image nor a video, so its play/pause, close and seek controls
    /// stay pinned: no auto-hide timer is scheduled and a tap on the surface cannot hide
    /// them. Video keeps its auto-hide, except in the trailer editor (`accessoryControls`),
    /// whose save, share and fullscreen buttons must stay reachable on a fresh result.
    /// An error has no player surface to tap, so its close button must not hide either.
    private var requiresAlwaysVisibleChrome: Bool {
        accessoryControls != nil
            || editorCompact
            || viewModel.errorMessage != nil
            || viewModel.isLoading
            || viewModel.isPreparingVideo
            || !viewModel.isPlaying
            || isAccessibilityTouchExplorationActive
            || !(viewModel.currentItem.isImage || viewModel.currentItem.isVideo)
    }

    private func resumeSuspendedPlaybackIfReady() {
        guard !playbackSuspended, resumeAfterSuspension, viewModel.hasVideoPlayer else { return }
        if !viewModel.isPlaying { viewModel.togglePlayback() }
        resumeAfterSuspension = false
    }

    private func closePreview() {
        // Music must stop sounding the moment it is closed, not when the cover finishes
        // animating away.
        if viewModel.currentItem.isAudio { viewModel.tearDown() }
        if let onClose { onClose() } else { dismiss() }
    }

    private func topBar(
        availableWidth: CGFloat,
        showsPosition: Bool
    ) -> some View {
        let isNarrow = availableWidth < ui(240)
        let isCompact = availableWidth < ui(380)

        return Group {
            if isNarrow {
                VStack(spacing: ui(6)) {
                    HStack(spacing: ui(6)) {
                        Button {
                            closePreview()
                        } label: {
                            previewCloseLabel
                        }
                        .accessibilityLabel("미리보기 닫기")

                        Spacer(minLength: ui(4))

                        Text(viewModel.currentItem.name)
                            .font(.ui(.caption))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .minimumScaleFactor(0.6)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)

                        Spacer(minLength: ui(4))

                        Button { shareCurrentItem() } label: {
                            SharedPlayerCircleLabel(systemImage: "square.and.arrow.up")
                        }
                        .disabled(playbackSuspended || shareCoordinator.isPreparing || viewModel.isPreparingExternalPlayback)
                        .accessibilityLabel("현재 파일 공유")
                    }

                    if let accessoryControls {
                        HStack(spacing: ui(6)) {
                            Spacer(minLength: 0)
                            accessoryControls
                            Spacer(minLength: 0)
                        }
                    }
                }
            } else {
                HStack(spacing: ui(isCompact ? 6 : 10)) {
                    Button {
                        closePreview()
                    } label: {
                        previewCloseLabel
                    }
                    .accessibilityLabel("미리보기 닫기")
                    .layoutPriority(1)

                    VStack(spacing: ui(2)) {
                        Text(viewModel.currentItem.name)
                            .font(.system(size: ui(isCompact ? 14 : 16), weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .minimumScaleFactor(0.6)
                            .multilineTextAlignment(.center)

                        if showsPosition,
                           ((viewModel.currentItem.isImage && viewModel.imageCount > 1)
                            || (viewModel.currentItem.isVideo && viewModel.itemsCount > 1)) {
                            positionLabel
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, ui(isCompact ? 2 : 4))
                    .layoutPriority(0)

                    HStack(spacing: ui(isCompact ? 6 : 8)) {
                        if let accessoryControls {
                            accessoryControls
                        }
                        Button { shareCurrentItem() } label: {
                            SharedPlayerCircleLabel(systemImage: "square.and.arrow.up")
                        }
                        .disabled(playbackSuspended || shareCoordinator.isPreparing || viewModel.isPreparingExternalPlayback)
                        .accessibilityLabel("현재 파일 공유")
                    }
                    .layoutPriority(1)
                }
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.45), radius: 5, y: 2)
    }

    private var shareErrorBinding: Binding<Bool> {
        Binding(
            get: { shareCoordinator.errorMessage != nil },
            set: { if !$0 { shareCoordinator.errorMessage = nil } }
        )
    }

    private func shareCurrentItem() {
        if let url = viewModel.localURL {
            shareCoordinator.prepare(
                cachedURL: url,
                originalFilename: viewModel.currentItem.name
            )
            return
        }
        Task {
            do {
                let url = try await viewModel.prepareExternalPlaybackFile()
                shareCoordinator.prepare(
                    cachedURL: url,
                    originalFilename: viewModel.currentItem.name
                )
            } catch {
                shareCoordinator.errorMessage = error.localizedDescription
            }
        }
    }

    private func bottomControls(availableWidth: CGFloat) -> some View {
        let needsStackedControls: Bool = {
            if viewModel.itemsCount > 1 {
                return availableWidth < ui(460)
            } else {
                return availableWidth < ui(300)
            }
        }()

        return VStack(spacing: ui(needsStackedControls ? 6 : 10)) {
            if needsStackedControls {
                if viewModel.currentItem.isPlayerMedia, viewModel.hasVideoPlayer {
                    videoProgressBar(compact: true)
                        .frame(maxWidth: .infinity)
                }

                HStack(spacing: ui(8)) {
                    transportControls

                    Spacer(minLength: ui(8))

                    playbackStatusControls
                }
                .frame(maxWidth: .infinity)
            } else {
                HStack(spacing: ui(availableWidth < ui(600) ? 8 : 12)) {
                    transportControls

                    if viewModel.currentItem.isPlayerMedia, viewModel.hasVideoPlayer {
                        videoProgressBar(compact: availableWidth < ui(600))
                            .frame(maxWidth: .infinity)
                    } else {
                        Spacer(minLength: ui(16))
                    }

                    playbackStatusControls
                }
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.38), radius: 10, y: 4)
    }

    @ViewBuilder
    private func videoProgressBar(compact: Bool) -> some View {
        if !viewModel.isPreparingVideo, let compatibilityPlayer = viewModel.compatibilityPlayer {
            CompatibilityVideoProgressBar(
                player: compatibilityPlayer,
                sourceLabel: viewModel.videoPlaybackSource?.title,
                compact: compact
            )
            .id(ObjectIdentifier(compatibilityPlayer))
        } else if !viewModel.isPreparingVideo, let player = viewModel.player {
            SharedVideoProgressBar(
                player: player,
                sourceLabel: viewModel.videoPlaybackSource?.title,
                compact: compact
            )
            .id(ObjectIdentifier(player))
        }
    }

    private var shouldOmitPlayPauseInTransport: Bool {
        #if targetEnvironment(macCatalyst)
        editorCompact && timelineBridge != nil
        #else
        false
        #endif
    }

    private var transportControls: some View {
        let canNavigate = viewModel.currentItem.isImage
            ? viewModel.imageCount > 1
            : viewModel.itemsCount > 1

        return HStack(spacing: ui(8)) {
            if canNavigate {
                Button {
                    if viewModel.currentItem.isImage {
                        viewModel.navigateImage(by: -1, autoplay: viewModel.isPlaying)
                    } else {
                        viewModel.navigate(by: -1, autoplay: true)
                    }
                    revealControls()
                } label: {
                    SharedPlayerCircleLabel(systemImage: "backward.end.fill")
                }
                .accessibilityLabel(viewModel.currentItem.isImage ? "이전 사진" : "이전 미디어")
            }

            if !shouldOmitPlayPauseInTransport {
                Button {
                    viewModel.togglePlayback()
                    revealControls()
                } label: {
                    SharedPlayerCircleLabel(
                        systemImage: viewModel.isPlaying ? "pause.fill" : "play.fill"
                    )
                }
                .disabled(viewModel.currentItem.isImage && viewModel.imageCount <= 1)
                .accessibilityLabel(viewModel.isPlaying ? "일시 정지" : "재생")
                .keyboardShortcut(.space, modifiers: [])
            }

            if canNavigate {
                Button {
                    if viewModel.currentItem.isImage {
                        viewModel.navigateImage(by: 1, autoplay: viewModel.isPlaying)
                    } else {
                        viewModel.navigate(by: 1, autoplay: true)
                    }
                    revealControls()
                } label: {
                    SharedPlayerCircleLabel(systemImage: "forward.end.fill")
                }
                .accessibilityLabel(viewModel.currentItem.isImage ? "다음 사진" : "다음 미디어")
            }
        }
    }

    @ViewBuilder
    private var playbackStatusControls: some View {
        HStack(spacing: ui(8)) {
            if viewModel.currentItem.isImage {
                if viewModel.imageCount > 1 {
                    positionLabel
                    photoPlaybackModeControl
                }
                photoAdvanceIntervalControl
            } else if viewModel.currentItem.isVideo {
                if viewModel.itemsCount > 1 {
                    positionLabel
                    videoPlaybackModeControl
                } else {
                    videoRepeatControl
                }
                videoAspectControl
            } else if viewModel.currentItem.isPlayerMedia {
                if viewModel.itemsCount > 1 {
                    positionLabel
                    videoPlaybackModeControl
                } else {
                    videoRepeatControl
                }
            } else {
                if viewModel.itemsCount > 1 {
                    positionLabel
                }
            }
        }
    }

    private var positionLabel: some View {
        let (current, total) = viewModel.currentItem.isImage
            ? (viewModel.currentImageIndex + 1, viewModel.imageCount)
            : (viewModel.currentIndex + 1, viewModel.itemsCount)

        return Text("\(current) / \(total)")
            .font(.system(size: ui(12), weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: ui(44), height: ui(44))
            .background(Color.black.opacity(0.28), in: Circle())
            .overlay {
                Circle().stroke(Color.white.opacity(0.18), lineWidth: 1)
            }
            .frame(minWidth: ui(48), minHeight: ui(48))
            .contentShape(Rectangle())
            .accessibilityLabel("전체 \(total)개 중 \(current)번째")
    }

    private var photoPlaybackModeControl: some View {
        Menu {
            Section("사진 반복") {
                ForEach(PreviewPlaybackMode.allCases) { mode in
                    Button {
                        viewModel.setPlaybackMode(mode)
                        revealControls()
                    } label: {
                        Label(
                            mode.title,
                            interfaceSystemImage: viewModel.playbackMode == mode
                                ? "checkmark"
                                : mode.systemImage
                        )
                    }
                }
            }

            Section("사진 전환 간격") {
                ForEach(PhotoAdvanceInterval.allCases) { interval in
                    Button {
                        viewModel.setPhotoAdvanceInterval(interval)
                        revealControls()
                    } label: {
                        Label(
                            interval.title,
                            interfaceSystemImage: viewModel.photoAdvanceInterval == interval
                                ? "checkmark"
                                : "timer"
                        )
                    }
                }
            }
        } label: {
            SharedPlayerCircleLabel(
                systemImage: viewModel.playbackMode.systemImage,
                isActive: viewModel.playbackMode != .repeatAll
            )
        }
        .accessibilityLabel(
            "사진 반복: \(viewModel.playbackMode.title), 간격 \(viewModel.photoAdvanceInterval.title)"
        )
    }

    private var photoAdvanceIntervalControl: some View {
        Menu {
            Section("사진 전환 간격") {
                ForEach(PhotoAdvanceInterval.allCases) { interval in
                    Button {
                        viewModel.setPhotoAdvanceInterval(interval)
                        revealControls()
                    } label: {
                        Label(
                            interval.title,
                            interfaceSystemImage: viewModel.photoAdvanceInterval == interval
                                ? "checkmark"
                                : "timer"
                        )
                    }
                }
            }
        } label: {
            Text(viewModel.photoAdvanceInterval.title)
                .font(.system(size: ui(13), weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(viewModel.photoAdvanceInterval != .fiveSeconds ? Color.accentColor : .white)
                .frame(width: ui(44), height: ui(44))
                .background(
                    (viewModel.photoAdvanceInterval != .fiveSeconds
                        ? Color.white.opacity(0.24)
                        : Color.black.opacity(0.32)),
                    in: Circle()
                )
                .overlay {
                    Circle()
                        .stroke(
                            viewModel.photoAdvanceInterval != .fiveSeconds
                                ? Color.accentColor.opacity(0.9)
                                : Color.white.opacity(0.22),
                            lineWidth: 1
                        )
                }
                .frame(minWidth: ui(48), minHeight: ui(48))
                .contentShape(Rectangle())
        }
        .accessibilityLabel("사진 전환 간격: \(viewModel.photoAdvanceInterval.title)")
    }

    private var videoPlaybackModeControl: some View {
        Menu {
            Section("재생 방식") {
                ForEach(PreviewPlaybackMode.allCases) { mode in
                    Button {
                        viewModel.setPlaybackMode(mode)
                        revealControls()
                    } label: {
                        Label(
                            mode.title,
                            interfaceSystemImage: viewModel.playbackMode == mode
                                ? "checkmark"
                                : mode.systemImage
                        )
                    }
                }
            }
        } label: {
            SharedPlayerCircleLabel(
                systemImage: viewModel.playbackMode.systemImage,
                isActive: viewModel.playbackMode != .repeatAll
            )
        }
        .accessibilityLabel("재생 방식: \(viewModel.playbackMode.title)")
    }

    private var videoRepeatControl: some View {
        Button {
            viewModel.toggleVideoLoop()
            revealControls()
        } label: {
            SharedPlayerCircleLabel(
                systemImage: "repeat.1",
                isActive: viewModel.videoLoopEnabled
            )
        }
        .accessibilityLabel(
            viewModel.videoLoopEnabled ? "한 항목 반복 켜짐" : "한 항목 반복 꺼짐"
        )
    }

    private var videoAspectControl: some View {
        Menu {
            ForEach(VideoAspectRatio.allCases) { aspect in
                Button {
                    viewModel.setVideoAspect(aspect)
                    revealControls()
                } label: {
                    Label(
                        aspect.title,
                        interfaceSystemImage: viewModel.videoAspect == aspect
                            ? "checkmark"
                            : aspect.systemImage
                    )
                }
            }
        } label: {
            SharedPlayerCircleLabel(
                systemImage: viewModel.videoAspect.systemImage,
                isActive: viewModel.videoAspect == .fill
            )
        }
        .accessibilityLabel("화면 비율: \(viewModel.videoAspect.title)")
    }

    private func seekHUD(text: String) -> some View {
        VStack(spacing: ui(5)) {
            Text(text)
                .font(.ui(.title3).monospacedDigit().weight(.semibold))
            Text("좌우로 움직여 시간 조절")
                .font(.ui(.caption))
                .foregroundStyle(.white.opacity(0.7))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, ui(20))
        .padding(.vertical, ui(13))
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: ui(14)))
        .overlay {
            RoundedRectangle(cornerRadius: ui(14))
                .stroke(.white.opacity(0.13), lineWidth: 0.5)
        }
    }

    private var videoDismissOpacity: Double {
        let progress = min(max(videoVerticalOffset / 360, 0), 0.45)
        return 1 - Double(progress)
    }

    private func volumeHUD(_ volume: Float) -> some View {
        HStack(spacing: ui(9)) {
            Image(interfaceSystemName: volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
            Text("\(Int((volume * 100).rounded()))%")
                .monospacedDigit()
        }
        .font(.system(size: ui(17), weight: .bold, design: .rounded))
        .foregroundStyle(.white)
        .padding(.horizontal, ui(16))
        .padding(.vertical, ui(10))
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func videoDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .onChanged { value in
                if videoDragAxis == nil {
                    let horizontalDistance = abs(value.translation.width)
                    let verticalDistance = abs(value.translation.height)
                    guard max(horizontalDistance, verticalDistance) >= 12 else { return }

                    if videoZoomScale > 1.01 {
                        videoDragAxis = .pan
                        videoPanStartOffset = videoZoomOffset
                    } else {
                        videoDragAxis = horizontalDistance > verticalDistance
                            ? .horizontal
                            : .vertical
                    }

                    if videoDragAxis == .horizontal {
                        viewModel.beginVideoScrub()
                    }
                }

                switch videoDragAxis {
                case .horizontal:
                    viewModel.updateVideoScrub(
                        horizontalTranslation: value.translation.width,
                        viewWidth: max(size.width, 1)
                    )
                case .vertical:
#if targetEnvironment(macCatalyst)
                    videoVerticalOffset = max(0, value.translation.height)
#else
                    let verticalMode = RemotePreviewVerticalDragMode.resolve(
                        existing: videoVerticalDragMode,
                        verticalTranslation: value.translation.height
                    )
                    videoVerticalDragMode = verticalMode
                    if verticalMode == .volume {
                        if volumeDragStart == nil {
                            volumeDragStart = AVAudioSession.sharedInstance().outputVolume
                        }
                        let start = volumeDragStart ?? 0
                        let target = min(max(start - Float(value.translation.height / 360), 0), 1)
                        videoDragVolume = target
                        systemVolumeSlider?.setValue(target, animated: false)
                        systemVolumeSlider?.sendActions(for: .valueChanged)
                    } else {
                        videoVerticalOffset = max(0, value.translation.height)
                    }
#endif
                case .pan:
                    videoZoomOffset = clampedVideoOffset(
                        CGSize(
                            width: videoPanStartOffset.width + value.translation.width,
                            height: videoPanStartOffset.height + value.translation.height
                        ),
                        in: size
                    )
                case nil:
                    break
                }
            }
            .onEnded { value in
                defer { videoDragAxis = nil }

                switch videoDragAxis {
                case .horizontal:
                    viewModel.endVideoScrub()
                case .vertical:
#if targetEnvironment(macCatalyst)
                    let isDownwardDominant = value.translation.height > 0
                        && abs(value.translation.height) > abs(value.translation.width)
                    if isDownwardDominant && value.translation.height >= 120 {
                        if !isEditorPreview {
                            viewModel.tearDown()
                        }
                        withAnimation(
                            .easeOut(duration: 0.16),
                            completionCriteria: .logicallyComplete
                        ) {
                            videoVerticalOffset = size.height
                        } completion: {
                            var transaction = Transaction(animation: nil)
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                closePreview()
                            }
                        }
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            videoVerticalOffset = 0
                        }
                    }
#else
                    let shouldDismiss = videoVerticalDragMode == .dismiss
                    let isDownwardDominant = shouldDismiss
                        && value.translation.height > 0
                        && abs(value.translation.height) > abs(value.translation.width)
                    if isDownwardDominant && value.translation.height >= 120 {
                        if !isEditorPreview {
                            viewModel.tearDown()
                        }
                        withAnimation(
                            .easeOut(duration: 0.16),
                            completionCriteria: .logicallyComplete
                        ) {
                            videoVerticalOffset = size.height
                        } completion: {
                            var transaction = Transaction(animation: nil)
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                closePreview()
                            }
                        }
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            videoVerticalOffset = 0
                        }
                    }
                    volumeDragStart = nil
                    videoDragVolume = nil
                    videoVerticalDragMode = nil
#endif
                case .pan:
                    videoZoomOffset = clampedVideoOffset(videoZoomOffset, in: size)
                    videoPanStartOffset = videoZoomOffset
                case nil:
                    break
                }
            }
    }

    private func videoMagnificationGesture(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                videoZoomScale = min(
                    max(videoMagnificationStartScale * value.magnification, 0.5),
                    4
                )
                if videoZoomScale <= 1.01 { videoZoomOffset = .zero }
            }
            .onEnded { _ in
                videoMagnificationStartScale = videoZoomScale
                if videoZoomScale > 1.01 {
                    videoZoomOffset = clampedVideoOffset(videoZoomOffset, in: size)
                } else {
                    videoZoomOffset = .zero
                    videoPanStartOffset = .zero
                }
                revealControls()
            }
    }

    private func handleVideoSingleTap() {
        if isEditorPreview || RemotePreviewInteractionPolicy.shouldTogglePlaybackOnSingleTap(
            controlsAreVisible: areControlsVisible
        ) {
            viewModel.togglePlayback()
        }
        revealControls()
    }

    private func handleVideoDoubleTap() {
        let isZoomed = abs(videoZoomScale - 1) > 0.01
        let isPanned = abs(videoZoomOffset.width) > 1.0 || abs(videoZoomOffset.height) > 1.0
        guard isZoomed || isPanned else { return }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
            resetVideoTransform()
        }
        revealControls()
    }

    private func clampedVideoOffset(_ offset: CGSize, in size: CGSize) -> CGSize {
        let extra = max(videoZoomScale - 1, 0)
        return CGSize(
            width: min(max(offset.width, -size.width * extra / 2), size.width * extra / 2),
            height: min(max(offset.height, -size.height * extra / 2), size.height * extra / 2)
        )
    }

    private func resetVideoTransform() {
        videoDragAxis = nil
        videoVerticalDragMode = nil
        videoDragVolume = nil
        volumeDragStart = nil
        videoZoomScale = 1
        videoMagnificationStartScale = 1
        videoZoomOffset = .zero
        videoPanStartOffset = .zero
        videoVerticalOffset = 0
    }

    private func revealControls() {
        controlsHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { areControlsVisible = true }
        guard !requiresAlwaysVisibleChrome,
              viewModel.isPlaying,
              !viewModel.isLoading,
              !viewModel.isPreparingVideo,
              videoDragAxis == nil,
              !isAccessibilityTouchExplorationActive else { return }
        controlsHideTask = Task { @MainActor in
            try? await Task.sleep(for: RemotePreviewInteractionPolicy.controlsAutoHideDelay)
            guard !Task.isCancelled,
                  viewModel.isPlaying,
                  !viewModel.isLoading,
                  !viewModel.isPreparingVideo,
                  videoDragAxis == nil,
                  !self.isAccessibilityTouchExplorationActive else { return }
            withAnimation(.easeInOut(duration: 0.2)) { areControlsVisible = false }
        }
    }

#if targetEnvironment(macCatalyst)
    private func handleMacVideoVolumeScroll(deltaY: CGFloat) {
        let currentVolume: Float
        if let player = viewModel.player {
            currentVolume = player.volume
        } else if let bridge = timelineBridge {
            currentVolume = bridge.masterVolume
        } else {
            currentVolume = macPlayerVolume
        }

        let gain: Float = 1.0 / 360.0
        let target = min(max(currentVolume + Float(deltaY) * gain, 0), 1)

        macPlayerVolume = target
        timelineBridge?.masterVolume = target

        if let player = viewModel.player {
            player.volume = target
        }

        volumeHUDDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.12)) {
            videoDragVolume = target
        }
        volumeHUDDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                videoDragVolume = nil
            }
        }
    }
#endif
}

private struct RemoteVideoTapSurface: UIViewRepresentable {
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
#if targetEnvironment(macCatalyst)
    var onScrollVolume: ((CGFloat) -> Void)? = nil
#endif

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.doubleTap)
        )
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.singleTap)
        )
        singleTap.cancelsTouchesInView = false
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
#if targetEnvironment(macCatalyst)
        if onScrollVolume != nil {
            context.coordinator.setupScrollVolume(on: view)
        }
#endif
        return view
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(surface: self)
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.surface = self
#if targetEnvironment(macCatalyst)
        if onScrollVolume != nil && context.coordinator.scrollHandler == nil {
            context.coordinator.setupScrollVolume(on: uiView)
        }
#endif
    }

    @MainActor
    final class Coordinator: NSObject {
        var surface: RemoteVideoTapSurface
#if targetEnvironment(macCatalyst)
        var scrollHandler: MacVideoVolumeScrollHandler?
#endif

        init(surface: RemoteVideoTapSurface) {
            self.surface = surface
        }

        @objc func singleTap() { surface.onSingleTap() }
        @objc func doubleTap() { surface.onDoubleTap() }

#if targetEnvironment(macCatalyst)
        func setupScrollVolume(on view: UIView) {
            guard scrollHandler == nil else { return }
            let handler = MacVideoVolumeScrollHandler()
            handler.onDeltaY = { [weak self] dy in
                self?.surface.onScrollVolume?(dy)
            }
            _ = handler.attach(to: view)
            scrollHandler = handler
        }
#endif
    }
}

/// 편집기 안의 좁은 미리보기용 위치 줄: 시간 한 줄과 그 아래 슬라이더. 붙을 때 재생기의 지금 위치와
/// 길이를 바로 읽으므로, 멈춘 채 다시 붙어도 0:00 / 0:00으로 보이지 않는다.
private struct EditorCompactVideoProgress: View {
    let player: AVPlayer
    var showsTime = true

    @State private var currentSeconds = 0.0
    @State private var durationSeconds = 0.0
    @State private var timeObserver: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsTime {
                Text("\(formattedTime(currentSeconds)) / \(formattedTime(durationSeconds))")
                    .font(.system(size: ui(10), weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Slider(
                value: Binding(
                    get: { min(currentSeconds, sliderMaximum) },
                    set: { seek(to: $0) }
                ),
                in: 0...sliderMaximum
            )
            .tint(.white)
            .frame(minHeight: ui(30))
            .accessibilityLabel("재생 위치")
            .accessibilityValue("\(formattedTime(currentSeconds)) / \(formattedTime(durationSeconds))")
        }
        .onAppear {
            readCurrentPosition()
            startObserving()
        }
        .onDisappear(perform: stopObserving)
        .task {
            // 멈춘 채 처음 붙으면 주기 관찰이 불리지 않으므로 길이는 여기서 읽는다.
            guard let asset = player.currentItem?.asset,
                  let duration = try? await asset.load(.duration),
                  duration.seconds.isFinite, duration.seconds > 0 else { return }
            durationSeconds = duration.seconds
        }
    }

    private var sliderMaximum: Double { max(durationSeconds, 0.1) }

    private func readCurrentPosition() {
        let seconds = player.currentTime().seconds
        if seconds.isFinite { currentSeconds = max(0, seconds) }
        if let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            durationSeconds = duration
        }
    }

    private func seek(to seconds: Double) {
        currentSeconds = min(max(seconds, 0), sliderMaximum)
        player.seek(
            to: CMTime(seconds: currentSeconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func startObserving() {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { time in
            let seconds = time.seconds
            let duration = player.currentItem?.duration.seconds
            Task { @MainActor in
                if seconds.isFinite { currentSeconds = max(0, seconds) }
                if let duration, duration.isFinite, duration > 0 {
                    durationSeconds = duration
                }
            }
        }
    }

    private func stopObserving() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    private func formattedTime(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded()), 0)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

enum RemotePreviewContentKind: Equatable {
    case loading
    case error
    case image
    case video
    case quickLook

    static func resolve(
        isImage: Bool,
        isVideo: Bool,
        hasImage: Bool,
        hasPlayer: Bool,
        hasLocalURL: Bool,
        hasError: Bool
    ) -> Self {
        if hasError { return .error }
        if isImage, hasImage { return .image }
        if isVideo, hasPlayer { return .video }
        if !isImage, !isVideo, hasLocalURL { return .quickLook }
        return .loading
    }
}

enum RemoteVideoLoadStrategy: Equatable {
    case fullDownload
    case rangeStreaming

    static func resolve(
        supportsRangeStreaming: Bool,
        fileSize: Int64?
    ) -> Self {
        guard supportsRangeStreaming,
              let fileSize,
              fileSize > 0 else {
            return .fullDownload
        }
        return .rangeStreaming
    }
}

private enum PreviewDragAxis {
    case horizontal
    case vertical
    case pan
}

enum PreviewPlaybackMode: String, CaseIterable, Identifiable {
    case repeatAll = "repeatAll"
    case shuffle = "shuffle"
    case repeatOne = "repeatOne"
    case once = "once"

    var id: Self { self }

    var title: String {
        switch self {
        case .repeatAll: "전체 반복"
        case .shuffle: "임의 재생"
        case .repeatOne: "한 항목 반복"
        case .once: "한 번 재생"
        }
    }

    var systemImage: String {
        switch self {
        case .repeatAll: "repeat"
        case .shuffle: "shuffle"
        case .repeatOne: "repeat.1"
        case .once: "arrow.forward.to.line"
        }
    }

    init?(persistedValue: String) {
        switch persistedValue {
        case "repeatAll", "ALL_REPEAT": self = .repeatAll
        case "shuffle", "SHUFFLE": self = .shuffle
        case "repeatOne", "ONE_REPEAT": self = .repeatOne
        case "once", "ONCE", "repeatOff", "off": self = .once
        default: return nil
        }
    }
}

enum VideoAspectRatio: String, CaseIterable, Identifiable {
    case fit = "fit"
    case fill = "fill"

    var id: Self { self }

    var title: String {
        switch self {
        case .fit: "화면에 맞추기"
        case .fill: "화면 채우기"
        }
    }

    var systemImage: String {
        switch self {
        case .fit: "arrow.down.right.and.arrow.up.left"
        case .fill: "arrow.up.left.and.arrow.down.right"
        }
    }

    var videoGravity: AVLayerVideoGravity {
        switch self {
        case .fit: .resizeAspect
        case .fill: .resizeAspectFill
        }
    }
}

enum PhotoAdvanceInterval: Int, CaseIterable, Identifiable {
    case oneSecond = 1
    case twoSeconds = 2
    case threeSeconds = 3
    case fiveSeconds = 5
    case tenSeconds = 10
    case fifteenSeconds = 15
    case thirtySeconds = 30

    var id: Int { rawValue }
    var title: String { "\(rawValue)초" }
}

@MainActor
final class RemotePreviewViewModel: ObservableObject {
    @Published private(set) var currentIndex: Int
    @Published private(set) var localURL: URL?
    @Published private(set) var image: UIImage?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var compatibilityPlayer: CompatibilityVideoPlayer?
    @Published private(set) var isLoading = false
    @Published private(set) var isPreparingVideo = false
    @Published private(set) var isPreparingExternalPlayback = false
    @Published private(set) var downloadProgress: RemoteDownloadProgress?
    @Published private(set) var streamedVideoByteCount: Int64 = 0
    @Published private(set) var videoPlaybackSource: RemoteVideoPlaybackSource?
    @Published private(set) var isPlaying = true
    @Published private(set) var playbackMode: PreviewPlaybackMode = .repeatAll
    @Published private(set) var photoAdvanceInterval: PhotoAdvanceInterval
    @Published private(set) var photoAdvanceStartedAt: Date?
    @Published private(set) var videoLoopEnabled: Bool = true
    @Published private(set) var videoAspect: VideoAspectRatio = .fit
    @Published private(set) var seekHUDText: String?
    @Published var errorMessage: String?

    let items: [RemoteFileItem]

    private let service: any RemoteFileService
    private let relatedItems: [RemoteFileItem]
    private var downloadedURLs: [RemoteFileItem.ID: URL] = [:]
    private var photoAdvanceTask: Task<Void, Never>?
    private var seekHUDDismissTask: Task<Void, Never>?
    private var scrubStartSeconds: Double?
    private var loadedVideoDurationSeconds: Double?
    private var activeLoadGeneration: UUID?
    private var streamingLoader: RemoteVideoStreamingLoader?
    private var playerItemStatusObservation: NSKeyValueObservation?
    private var videoPreparationTimeoutTask: Task<Void, Never>?
    private let compatibilityPlaybackWatchdog = CompatibilityPlaybackWatchdog()
    private var videoMetadataTask: Task<Void, Never>?
    private var externalSubtitleTask: Task<Void, Never>?
    private var activeDownloadTask: Task<URL, Error>?
    private var activeDownloadGeneration: UUID?
    private var downloadInactivityTask: Task<Void, Never>?
    private var downloadInactivityGeneration: UUID?
    private var lastDownloadActivity: ContinuousClock.Instant?
    private var didRetrySoftwareDecodingForCurrentItem = false
    private var currentItemWasSequentiallyAdvanced = false
    private var sequentiallyFailedItemIDs: Set<RemoteFileItem.ID> = []
    private let downloadInactivityTimeout: Duration
    private let downloadInactivityPollInterval: Duration
    private let compatibilityPlaybackStallTimeout: Duration
    private let compatibilityPlaybackPollInterval: Duration

    private static let photoAdvanceIntervalDefaultsKey = "previewPhotoAdvanceIntervalSeconds"
    private static let playbackModeDefaultsKey = "previewPlaybackMode"
    private static let videoLoopDefaultsKey = "previewVideoLoopEnabled"
    private static let videoAspectDefaultsKey = "previewVideoAspectRatio"

    var currentItem: RemoteFileItem { items[currentIndex] }
    var itemsCount: Int { items.count }
    var hasVideoPlayer: Bool { player != nil || compatibilityPlayer != nil }
    func photoAdvanceProgress(at date: Date) -> CGFloat {
        guard currentItem.isImage,
              isPlaying else { return 0 }
        return RemotePreviewInteractionPolicy.slideshowProgress(
            startedAt: photoAdvanceStartedAt,
            intervalSeconds: photoAdvanceInterval.rawValue,
            now: date
        )
    }

    init(
        items: [RemoteFileItem],
        relatedItems: [RemoteFileItem]? = nil,
        initialItemID: RemoteFileItem.ID,
        service: any RemoteFileService,
        downloadInactivityTimeout: Duration = .seconds(20),
        downloadInactivityPollInterval: Duration = .seconds(1),
        compatibilityPlaybackStallTimeout: Duration = .seconds(12),
        compatibilityPlaybackPollInterval: Duration = .seconds(1)
    ) {
        precondition(!items.isEmpty)
        self.items = items
        self.relatedItems = relatedItems ?? items
        self.service = service
        self.downloadInactivityTimeout = downloadInactivityTimeout
        self.downloadInactivityPollInterval = downloadInactivityPollInterval
        self.compatibilityPlaybackStallTimeout = compatibilityPlaybackStallTimeout
        self.compatibilityPlaybackPollInterval = compatibilityPlaybackPollInterval
        currentIndex = items.firstIndex(where: { $0.id == initialItemID }) ?? 0
        let savedInterval = UserDefaults.standard.integer(
            forKey: Self.photoAdvanceIntervalDefaultsKey
        )
        photoAdvanceInterval = PhotoAdvanceInterval(rawValue: savedInterval) ?? .fiveSeconds
        playbackMode = PreviewPlaybackMode(
            persistedValue: UserDefaults.standard.string(forKey: Self.playbackModeDefaultsKey) ?? ""
        ) ?? .repeatAll
        if UserDefaults.standard.object(forKey: Self.videoLoopDefaultsKey) != nil {
            videoLoopEnabled = UserDefaults.standard.bool(forKey: Self.videoLoopDefaultsKey)
        } else {
            videoLoopEnabled = true
        }
        let savedAspect = UserDefaults.standard.string(forKey: Self.videoAspectDefaultsKey) ?? ""
        videoAspect = VideoAspectRatio(rawValue: savedAspect) ?? .fit
        if items[currentIndex].isImage {
            isPlaying = false
        }
    }

    func loadCurrentItem(
        forceFullDownload: Bool = false,
        forceCompatibilityPlayer: Bool = false,
        prefersSoftwareDecoding: Bool = false
    ) async {
        let requestedItem = currentItem
        guard !isLoading else { return }
        let requiresLocalCompatibilityInspection =
            CompatibilityVideoFormatPolicy.requiresLocalCompatibilityInspection(
                for: requestedItem
            )
        var effectiveSoftwareDecoding = prefersSoftwareDecoding
        let generation = UUID()
        activeLoadGeneration = generation

        isLoading = true
        errorMessage = nil
        player?.pause()
        player = nil
        compatibilityPlayer?.stop()
        compatibilityPlayer = nil
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        compatibilityPlaybackWatchdog.stop()
        videoMetadataTask?.cancel()
        videoMetadataTask = nil
        externalSubtitleTask?.cancel()
        externalSubtitleTask = nil
        cancelActiveDownload()
        stopDownloadInactivityWatchdog()
        isPreparingVideo = false
        streamingLoader?.cancel()
        streamingLoader = nil
        localURL = nil
        image = nil
        downloadProgress = nil
        streamedVideoByteCount = 0
        videoPlaybackSource = nil
        loadedVideoDurationSeconds = nil
        defer {
            cancelActiveDownload(generation: generation)
            stopDownloadInactivityWatchdog(generation: generation)
            if isCurrentLoad(generation, itemID: requestedItem.id) {
                isLoading = false
                activeLoadGeneration = nil
            }
        }

        do {
            let shouldUseCompatibilityPlayer = forceCompatibilityPlayer
                || CompatibilityVideoFormatPolicy.prefersCompatibilityPlayer(
                    for: requestedItem
                )
            if requestedItem.isPlayerMedia,
               shouldUseCompatibilityPlayer,
                !requiresLocalCompatibilityInspection,
                !forceFullDownload,
                RemoteVideoLoadStrategy.resolve(
                    supportsRangeStreaming: service.supportsRangeStreaming,
                    fileSize: requestedItem.size
                ) == .rangeStreaming {
                videoPlaybackSource = .partial
                await CompatibilityRemoteVideoThumbnailGenerator.cancelAll()
                try Task.checkCancellation()
                let newPlayer = try CompatibilityVideoPlayer(
                    item: requestedItem,
                    service: service,
                    prefersSoftwareDecoding: effectiveSoftwareDecoding,
                    onTransfer: { [weak self] byteCount in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.currentItem.id == requestedItem.id else { return }
                            self.streamedVideoByteCount = Int64(byteCount)
                        }
                    }
                )
                guard isCurrentLoad(generation, itemID: requestedItem.id) else {
                    newPlayer.stop()
                    return
                }
                installCompatibilityPlayer(newPlayer, for: requestedItem.id)
                attachExternalSubtitleIfAvailable(
                    to: newPlayer,
                    for: requestedItem
                )
                downloadProgress = nil
                if isPlaying { newPlayer.play() }
                return
            }

            if requestedItem.isPlayerMedia,
               !shouldUseCompatibilityPlayer,
               !forceFullDownload,
               RemoteVideoLoadStrategy.resolve(
                    supportsRangeStreaming: service.supportsRangeStreaming,
                    fileSize: requestedItem.size
               ) == .rangeStreaming {
                videoPlaybackSource = .partial
                streamingLoader?.cancel()
                let loader = RemoteVideoStreamingLoader(
                    item: requestedItem,
                    service: service
                )
                streamingLoader = loader
                let newPlayer = AVPlayer(
                    playerItem: AVPlayerItem(asset: loader.asset)
                )
                guard isCurrentLoad(generation, itemID: requestedItem.id) else {
                    loader.cancel()
                    return
                }
                installPlayer(newPlayer, for: requestedItem.id)
                downloadProgress = nil
                if isPlaying {
                    SharedMediaAudioSession.activatePlayback()
                    newPlayer.play()
                }
                return
            }

            let url: URL
            if requestedItem.isPlayerMedia {
                videoPlaybackSource = .completeFile
            }
            if let cachedURL = downloadedURLs[requestedItem.id],
               FileManager.default.fileExists(atPath: cachedURL.path) {
                url = cachedURL
            } else {
                beginDownloadInactivityWatchdog(
                    generation: generation,
                    itemID: requestedItem.id
                )
                let service = service
                let downloadTask = Task {
                    try await service.download(requestedItem) { [weak self] progress in
                        await self?.updateDownloadProgress(
                            progress,
                            generation: generation,
                            itemID: requestedItem.id
                        )
                    }
                }
                activeDownloadTask = downloadTask
                activeDownloadGeneration = generation
                url = try await withTaskCancellationHandler {
                    try await downloadTask.value
                } onCancel: {
                    downloadTask.cancel()
                }
                clearActiveDownload(generation: generation)
                stopDownloadInactivityWatchdog(generation: generation)
                guard isCurrentLoad(generation, itemID: requestedItem.id) else {
                    throw CancellationError()
                }
                downloadedURLs[requestedItem.id] = url
            }

            guard isCurrentLoad(generation, itemID: requestedItem.id) else { return }
            localURL = url

            if requestedItem.isVideo,
               requiresLocalCompatibilityInspection,
               await CompatibilityVideoRiskPolicy.hasHighFrameRateH264LevelMismatch(
                   at: url
               ) {
                guard isCurrentLoad(generation, itemID: requestedItem.id) else { return }
                effectiveSoftwareDecoding = true
                didRetrySoftwareDecodingForCurrentItem = true
            }

            if requestedItem.isImage {
                // Animated GIFs play in the same zoomable surface; every
                // other image keeps the single downsampled still frame.
                if let animatedFrames = try await AnimatedImageDecoder.decodeGIF(
                    fileURL: url,
                    maximumPixelSize: 4_096
                ), let animatedImage = animatedFrames.makeUIImage() {
                    guard isCurrentLoad(generation, itemID: requestedItem.id) else { return }
                    image = animatedImage
                } else {
                    let decodedImage = try await RemoteImageDecoder.downsample(
                        fileURL: url,
                        maximumPixelSize: 4_096
                    )
                    guard isCurrentLoad(generation, itemID: requestedItem.id) else { return }
                    image = UIImage(cgImage: decodedImage.image)
                }
                downloadProgress = nil
                schedulePhotoAdvance()
            } else if requestedItem.isPlayerMedia {
                guard isCurrentLoad(generation, itemID: requestedItem.id) else { return }
                if shouldUseCompatibilityPlayer {
                    let newPlayer = try CompatibilityVideoPlayer(
                        localURL: url,
                        prefersSoftwareDecoding: effectiveSoftwareDecoding
                    )
                    installCompatibilityPlayer(newPlayer, for: requestedItem.id)
                    attachExternalSubtitleIfAvailable(
                        to: newPlayer,
                        for: requestedItem
                    )
                    downloadProgress = nil
                    if isPlaying { newPlayer.play() }
                } else {
                    let asset = AVURLAsset(url: url)
                    let newPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    installPlayer(newPlayer, for: requestedItem.id)
                    downloadProgress = nil
                    if isPlaying {
                        SharedMediaAudioSession.activatePlayback()
                        newPlayer.play()
                    }
                    videoMetadataTask = Task { [weak self, weak newPlayer] in
                        let duration = try? await asset.load(.duration)
                        guard !Task.isCancelled,
                              let self,
                              let newPlayer,
                              self.player === newPlayer,
                              self.currentItem.id == requestedItem.id,
                              let duration,
                              duration.seconds.isFinite else { return }
                        self.loadedVideoDurationSeconds = duration.seconds
                    }
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentLoad(generation, itemID: requestedItem.id) else { return }
            if requestedItem.isPlayerMedia {
                handleTerminalPlaybackFailure(
                    error.localizedDescription,
                    itemID: requestedItem.id
                )
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    func retryCurrentItem() async {
        didRetrySoftwareDecodingForCurrentItem = false
        errorMessage = nil
        await loadCurrentItem()
    }

    func prepareExternalPlaybackFile() async throws -> URL {
        let item = currentItem
        if let localURL,
           FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }
        guard !isPreparingExternalPlayback else {
            throw PreviewExternalPlaybackError.preparationInProgress
        }

        isPreparingExternalPlayback = true
        defer { isPreparingExternalPlayback = false }
        await loadCurrentItem(
            forceFullDownload: true,
            forceCompatibilityPlayer: item.isPlayerMedia,
            prefersSoftwareDecoding: didRetrySoftwareDecodingForCurrentItem
        )
        guard currentItem.id == item.id,
              let localURL,
              FileManager.default.fileExists(atPath: localURL.path) else {
            throw PreviewExternalPlaybackError.localFileUnavailable
        }
        return localURL
    }

    var playbackService: any RemoteFileService { service }

    var existingLocalFileURL: URL? {
        guard let localURL, FileManager.default.fileExists(atPath: localURL.path) else { return nil }
        return localURL
    }

    private func reportPlaybackFailure(for itemID: RemoteFileItem.ID) {
        guard currentItem.id == itemID else { return }
        errorMessage = errorMessage ?? "전용 플레이어에서 이 영상을 재생할 수 없습니다."
    }

    var imageIndices: [Int] {
        items.indices.filter { items[$0].isImage }
    }

    var imageCount: Int {
        imageIndices.count
    }

    var currentImageIndex: Int {
        imageIndices.firstIndex(of: currentIndex) ?? 0
    }

    func navigateImage(by offset: Int, autoplay: Bool = false) {
        let images = imageIndices
        guard images.count > 1, offset != 0 else { return }

        if autoplay {
            isPlaying = true
        }

        let count = images.count
        let currentPos = images.firstIndex(of: currentIndex) ?? 0
        let nextPos = (currentPos + offset % count + count) % count
        move(to: images[nextPos], sequentialAdvance: false)
    }

    func navigate(by offset: Int, autoplay: Bool = false) {
        guard items.count > 1, offset != 0 else { return }

        if autoplay {
            isPlaying = true
        }

        let count = items.count
        let nextIndex = (currentIndex + offset % count + count) % count
        move(to: nextIndex, sequentialAdvance: false)
    }

    func togglePlayback() {
        if currentItem.isImage, imageCount <= 1 {
            return
        }
        isPlaying.toggle()

        if currentItem.isPlayerMedia {
            if isPlaying {
                SharedMediaAudioSession.activatePlayback()
                if let compatibilityPlayer {
                    compatibilityPlayer.play()
                } else {
                    player?.play()
                }
            } else {
                player?.pause()
                compatibilityPlayer?.pause()
            }
        } else if currentItem.isImage {
            if isPlaying {
                schedulePhotoAdvance()
            } else {
                photoAdvanceTask?.cancel()
                photoAdvanceTask = nil
                photoAdvanceStartedAt = nil
            }
        }
    }

    func setPlaybackMode(_ mode: PreviewPlaybackMode) {
        playbackMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.playbackModeDefaultsKey)
        if currentItem.isImage, isPlaying {
            schedulePhotoAdvance()
        }
    }

    func setPhotoAdvanceInterval(_ interval: PhotoAdvanceInterval) {
        photoAdvanceInterval = interval
        UserDefaults.standard.set(
            interval.rawValue,
            forKey: Self.photoAdvanceIntervalDefaultsKey
        )
        if currentItem.isImage, isPlaying {
            schedulePhotoAdvance()
        }
    }

    func toggleVideoLoop() {
        setVideoLoop(!videoLoopEnabled)
    }

    func setVideoLoop(_ enabled: Bool) {
        videoLoopEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.videoLoopDefaultsKey)
    }

    func setVideoAspect(_ aspect: VideoAspectRatio) {
        videoAspect = aspect
        UserDefaults.standard.set(aspect.rawValue, forKey: Self.videoAspectDefaultsKey)
    }

    func videoDidFinish() {
        guard currentItem.isPlayerMedia else { return }

        if currentItem.isVideo, items.count <= 1 {
            if videoLoopEnabled {
                replayCurrentVideo()
            } else {
                isPlaying = false
                player?.pause()
                compatibilityPlayer?.pause()
            }
            return
        }

        switch playbackMode {
        case .once:
            isPlaying = false
            player?.pause()
            compatibilityPlayer?.pause()
        case .repeatOne:
            replayCurrentVideo()
        case .repeatAll:
            if items.count == 1 {
                replayCurrentVideo()
            } else {
                move(to: (currentIndex + 1) % items.count, sequentialAdvance: true)
            }
        case .shuffle:
            if let randomIndex = randomNextIndex() {
                move(to: randomIndex, sequentialAdvance: true)
            } else {
                replayCurrentVideo()
            }
        }
    }

    private func randomNextIndex() -> Int? {
        guard items.count > 1 else { return nil }
        var candidate = currentIndex
        while candidate == currentIndex {
            candidate = Int.random(in: items.indices)
        }
        return candidate
    }

    func beginVideoScrub() {
        guard currentItem.isPlayerMedia else { return }
        let currentSeconds: Double?
        if let compatibilityPlayer {
            currentSeconds = compatibilityPlayer.currentSeconds
        } else if let player {
            currentSeconds = finiteSeconds(player.currentTime())
        } else {
            currentSeconds = nil
        }
        guard let currentSeconds else { return }

        scrubStartSeconds = currentSeconds
        seekHUDDismissTask?.cancel()
        player?.pause()
        compatibilityPlayer?.pause()
    }

    func updateVideoScrub(horizontalTranslation: CGFloat, viewWidth: CGFloat) {
        guard let startSeconds = scrubStartSeconds,
              let durationSeconds = videoDurationSeconds else { return }

        let delta = Double(horizontalTranslation / viewWidth) * durationSeconds
        let targetSeconds = min(max(startSeconds + delta, 0), durationSeconds)
        if let compatibilityPlayer {
            compatibilityPlayer.seek(to: targetSeconds)
        } else if let player {
            let targetTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
            player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        seekHUDText = "\(formatTime(targetSeconds)) / \(formatTime(durationSeconds))"
    }

    func endVideoScrub() {
        guard scrubStartSeconds != nil else { return }
        scrubStartSeconds = nil

        if isPlaying {
            SharedMediaAudioSession.activatePlayback()
            if let compatibilityPlayer {
                compatibilityPlayer.play()
            } else {
                player?.play()
            }
        }

        seekHUDDismissTask?.cancel()
        seekHUDDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            self?.seekHUDText = nil
        }
    }

    /// 타임라인용 현재 위치와 전체 길이. 재생기가 아직 없거나 길이를 모르면 nil.
    func timelineSnapshot() -> (current: Double, duration: Double)? {
        guard currentItem.isPlayerMedia, let duration = videoDurationSeconds, duration > 0 else { return nil }
        let current: Double?
        if let compatibilityPlayer {
            current = compatibilityPlayer.currentSeconds
        } else if let player {
            current = finiteSeconds(player.currentTime())
        } else {
            current = nil
        }
        guard let current else { return nil }
        return (min(max(current, 0), duration), duration)
    }

    /// 재생/일시 정지 상태는 그대로 두고 그 자리로 이동한다.
    func seekVideo(to seconds: Double) {
        guard let duration = videoDurationSeconds else { return }
        let target = min(max(seconds, 0), duration)
        if let compatibilityPlayer {
            compatibilityPlayer.seek(to: target)
        } else if let player {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func pauseForLifecycle() {
        isPlaying = false
        photoAdvanceTask?.cancel()
        photoAdvanceTask = nil
        photoAdvanceStartedAt = nil
        seekHUDDismissTask?.cancel()
        seekHUDDismissTask = nil
        seekHUDText = nil
        scrubStartSeconds = nil
        player?.pause()
        compatibilityPlayer?.pause()
    }

    /// 멈춘 영상만 지금 위치로 다시 찾아가 화면과 새로 붙은 시간 표시를 그 위치로 맞춘다.
    func refreshPausedPosition() {
        guard !isPlaying, currentItem.isPlayerMedia, let player,
              player.currentItem?.status == .readyToPlay else { return }
        player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func tearDown() {
        pauseForLifecycle()
        streamingLoader?.cancel()
        streamingLoader = nil
        compatibilityPlayer?.stop()
        compatibilityPlayer = nil
        compatibilityPlaybackWatchdog.stop()
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        videoMetadataTask?.cancel()
        videoMetadataTask = nil
        externalSubtitleTask?.cancel()
        externalSubtitleTask = nil
        cancelActiveDownload()
        stopDownloadInactivityWatchdog()
        activeLoadGeneration = nil
        isLoading = false
        isPreparingVideo = false
        downloadProgress = nil
        videoPlaybackSource = nil
        didRetrySoftwareDecodingForCurrentItem = false
    }

    private func move(to index: Int, sequentialAdvance: Bool = false) {
        guard items.indices.contains(index), index != currentIndex else {
            if currentItem.isImage, isPlaying {
                schedulePhotoAdvance()
            }
            return
        }

        player?.pause()
        player = nil
        compatibilityPlayer?.stop()
        compatibilityPlayer = nil
        compatibilityPlaybackWatchdog.stop()
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        videoMetadataTask?.cancel()
        videoMetadataTask = nil
        externalSubtitleTask?.cancel()
        externalSubtitleTask = nil
        cancelActiveDownload()
        stopDownloadInactivityWatchdog()
        isPreparingVideo = false
        streamingLoader?.cancel()
        streamingLoader = nil
        photoAdvanceTask?.cancel()
        photoAdvanceTask = nil
        photoAdvanceStartedAt = nil
        seekHUDDismissTask?.cancel()
        seekHUDDismissTask = nil
        seekHUDText = nil
        scrubStartSeconds = nil
        loadedVideoDurationSeconds = nil
        activeLoadGeneration = nil
        localURL = nil
        image = nil
        downloadProgress = nil
        errorMessage = nil
        isLoading = false
        didRetrySoftwareDecodingForCurrentItem = false
        currentItemWasSequentiallyAdvanced = sequentialAdvance
        if !sequentialAdvance {
            sequentiallyFailedItemIDs.removeAll()
        }
        currentIndex = index
    }

    private func updateDownloadProgress(
        _ progress: RemoteDownloadProgress,
        generation: UUID,
        itemID: RemoteFileItem.ID
    ) {
        guard isCurrentLoad(generation, itemID: itemID) else { return }
        downloadProgress = progress
        lastDownloadActivity = ContinuousClock.now
    }

    private func installPlayer(
        _ newPlayer: AVPlayer,
        for itemID: RemoteFileItem.ID
    ) {
        playerItemStatusObservation?.invalidate()
        videoPreparationTimeoutTask?.cancel()
        player = newPlayer
        isPreparingVideo = true
        playerItemStatusObservation = newPlayer.currentItem?.observe(
            \.status,
            options: [.initial, .new]
        ) { [weak self] playerItem, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.currentItem.id == itemID,
                      self.player?.currentItem === playerItem else { return }
                switch playerItem.status {
                case .readyToPlay:
                    self.isPreparingVideo = false
                    self.videoPreparationTimeoutTask?.cancel()
                    self.videoPreparationTimeoutTask = nil
                    self.verifyVideoTrackIsDecodable(of: playerItem, itemID: itemID)
                case .failed:
                    let message = playerItem.error?.localizedDescription
                        ?? "지원하지 않는 영상 형식이거나 원격 데이터를 읽지 못했습니다."
                    self.handleVideoPreparationFailure(message, itemID: itemID)
                case .unknown:
                    self.isPreparingVideo = true
                @unknown default:
                    self.isPreparingVideo = true
                }
            }
        }
        videoPreparationTimeoutTask = Task { [weak self, weak newPlayer] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled,
                  let self,
                  let newPlayer,
                  self.player === newPlayer,
                  self.currentItem.id == itemID,
                  self.isPreparingVideo else { return }
            self.handleVideoPreparationFailure(
                "원격 영상 준비 시간이 너무 오래 걸립니다. 네트워크 상태를 확인한 뒤 다시 시도해 주세요.",
                itemID: itemID
            )
        }
    }

    /// A container can reach readyToPlay while its only video track cannot be decoded, which plays
    /// the sound over a black frame. Treat that as an unsupported format right away.
    private func verifyVideoTrackIsDecodable(of playerItem: AVPlayerItem, itemID: RemoteFileItem.ID) {
        guard currentItem.isVideo else { return }
        let asset = playerItem.asset
        Task { [weak self] in
            guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return }
            var hasDecodableTrack = false
            for track in tracks where (try? await track.load(.isDecodable)) != false {
                hasDecodableTrack = true
                break
            }
            guard !hasDecodableTrack,
                  let self,
                  self.currentItem.id == itemID,
                  self.player?.currentItem === playerItem else { return }
            self.handleVideoPreparationFailure(
                "이 영상의 화면 형식을 이 기기에서 재생할 수 없습니다.",
                itemID: itemID
            )
        }
    }

    private func installCompatibilityPlayer(
        _ newPlayer: CompatibilityVideoPlayer,
        for itemID: RemoteFileItem.ID
    ) {
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        videoPreparationTimeoutTask?.cancel()
        player = nil
        compatibilityPlayer = newPlayer
        isPreparingVideo = true
        newPlayer.onReady = { [weak self, weak newPlayer] in
            guard let self,
                  let newPlayer,
                  self.currentItem.id == itemID,
                  self.compatibilityPlayer === newPlayer else { return }
            self.isPreparingVideo = false
            self.videoPreparationTimeoutTask?.cancel()
            self.videoPreparationTimeoutTask = nil
            self.compatibilityPlaybackWatchdog.start(
                stallTimeout: self.compatibilityPlaybackStallTimeout,
                pollInterval: self.compatibilityPlaybackPollInterval,
                isPlaybackExpected: { [weak self, weak newPlayer] in
                    guard let self, let newPlayer else { return false }
                    return self.isPlaying
                        && self.scrubStartSeconds == nil
                        && UIApplication.shared.applicationState == .active
                        && self.compatibilityPlayer === newPlayer
                },
                currentSeconds: { [weak newPlayer] in
                    newPlayer?.currentSeconds ?? 0
                },
                videoFrameStats: { [weak newPlayer] in
                    newPlayer?.videoFrameStats
                        ?? CompatibilityVideoFrameStats(displayed: 0, late: 0, lost: 0)
                },
                onVideoOutputStall: { [weak self, weak newPlayer] in
                    guard let self,
                          let newPlayer,
                          self.compatibilityPlayer === newPlayer,
                          self.currentItem.id == itemID else { return }
                    self.reportPlaybackFailure(for: itemID)
                },
                onStall: { [weak self, weak newPlayer] in
                    guard let self,
                          let newPlayer,
                          self.compatibilityPlayer === newPlayer,
                          self.currentItem.id == itemID else { return }
                    let message = newPlayer.usesRemoteStream
                        ? "원격 영상 재생이 진행되지 않아 전체 파일로 다시 시도합니다."
                        : "영상 재생이 멈춰 소프트웨어 디코딩으로 다시 시도합니다."
                    self.failCompatibilityVideoPreparation(
                        message,
                        itemID: itemID
                    )
                }
            )
        }
        newPlayer.onPlaybackEnded = { [weak self, weak newPlayer] in
            guard let self,
                  let newPlayer,
                  self.currentItem.id == itemID,
                  self.compatibilityPlayer === newPlayer else { return }
            self.videoDidFinish()
        }
        newPlayer.onFailure = { [weak self, weak newPlayer] message in
            guard let self,
                  let newPlayer,
                  self.currentItem.id == itemID,
                  self.compatibilityPlayer === newPlayer else { return }
            self.failCompatibilityVideoPreparation(message, itemID: itemID)
        }
        videoPreparationTimeoutTask = Task { [weak self, weak newPlayer] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled,
                  let self,
                  let newPlayer,
                  self.compatibilityPlayer === newPlayer,
                  self.currentItem.id == itemID,
                  self.isPreparingVideo else { return }
            self.failCompatibilityVideoPreparation(
                "호환 영상 준비 시간이 너무 오래 걸립니다. 네트워크 상태를 확인한 뒤 다시 시도해 주세요.",
                itemID: itemID
            )
        }
    }

    private func attachExternalSubtitleIfAvailable(
        to player: CompatibilityVideoPlayer,
        for video: RemoteFileItem
    ) {
        guard let subtitle = CompatibilityExternalSubtitlePolicy.matchingSubtitle(
            for: video,
            in: relatedItems
        ) else { return }

        externalSubtitleTask?.cancel()
        externalSubtitleTask = Task { [weak self, weak player] in
            guard let self, let player else { return }
            do {
                let url: URL
                if let cachedURL = downloadedURLs[subtitle.id],
                   FileManager.default.fileExists(atPath: cachedURL.path) {
                    url = cachedURL
                } else {
                    url = try await service.download(subtitle)
                    try Task.checkCancellation()
                    downloadedURLs[subtitle.id] = url
                }
                guard !Task.isCancelled,
                      currentItem.id == video.id,
                      compatibilityPlayer === player else { return }
                player.addExternalSubtitle(at: url)
            } catch {
                // External subtitles are optional and must never block playback.
            }
        }
    }

    private func handleVideoPreparationFailure(
        _ message: String,
        itemID: RemoteFileItem.ID
    ) {
        guard currentItem.id == itemID else { return }

        #if targetEnvironment(macCatalyst)
        // No compatibility player exists on the Mac, so a full download would only delay the same
        // failure. Leave the black player now and show the installed-player choice.
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        failVideoPreparation(message, itemID: itemID)
        player = nil
        activeLoadGeneration = nil
        isLoading = false
        #else
        let wasRangeStreaming = streamingLoader != nil
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        playerItemStatusObservation?.invalidate()
        playerItemStatusObservation = nil
        player?.pause()
        player = nil
        streamingLoader?.cancel()
        streamingLoader = nil
        isPreparingVideo = false
        activeLoadGeneration = nil
        isLoading = false
        errorMessage = nil

        Task { [weak self] in
            await Task.yield()
            guard let self, self.currentItem.id == itemID else { return }
            await self.loadCurrentItem(
                forceFullDownload: !wasRangeStreaming,
                forceCompatibilityPlayer: true
            )
        }
        #endif
    }

    private func failCompatibilityVideoPreparation(
        _ message: String,
        itemID: RemoteFileItem.ID
    ) {
        guard currentItem.id == itemID else { return }
        let shouldRetryWithFullDownload = compatibilityPlayer?.usesRemoteStream == true
        let canRetryWithSoftwareDecoding = !shouldRetryWithFullDownload
            && !didRetrySoftwareDecodingForCurrentItem
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        compatibilityPlaybackWatchdog.stop()
        externalSubtitleTask?.cancel()
        externalSubtitleTask = nil
        isPreparingVideo = false
        compatibilityPlayer?.stop()
        compatibilityPlayer = nil
        streamedVideoByteCount = 0
        downloadProgress = nil

        if shouldRetryWithFullDownload {
            errorMessage = nil
            activeLoadGeneration = nil
            isLoading = false
            Task { [weak self] in
                await Task.yield()
                guard let self, self.currentItem.id == itemID else { return }
                await self.loadCurrentItem(
                    forceFullDownload: true,
                    forceCompatibilityPlayer: true,
                    prefersSoftwareDecoding: false
                )
            }
        } else if canRetryWithSoftwareDecoding {
            didRetrySoftwareDecodingForCurrentItem = true
            errorMessage = nil
            activeLoadGeneration = nil
            isLoading = false
            Task { [weak self] in
                await Task.yield()
                guard let self, self.currentItem.id == itemID else { return }
                await self.loadCurrentItem(
                    forceFullDownload: true,
                    forceCompatibilityPlayer: true,
                    prefersSoftwareDecoding: true
                )
            }
        } else {
            handleTerminalPlaybackFailure(message, itemID: itemID)
        }
    }

    private func failVideoPreparation(_ message: String, itemID: RemoteFileItem.ID) {
        guard currentItem.id == itemID else { return }
        videoPreparationTimeoutTask?.cancel()
        videoPreparationTimeoutTask = nil
        videoMetadataTask?.cancel()
        videoMetadataTask = nil
        isPreparingVideo = false
        player?.pause()
        streamingLoader?.cancel()
        streamingLoader = nil
        handleTerminalPlaybackFailure(message, itemID: itemID)
        downloadProgress = nil
    }

    private func handleTerminalPlaybackFailure(
        _ message: String,
        itemID: RemoteFileItem.ID
    ) {
        guard currentItem.id == itemID else { return }
        guard currentItemWasSequentiallyAdvanced else {
            errorMessage = "영상을 재생하지 못했습니다: \(message)"
            return
        }

        sequentiallyFailedItemIDs.insert(itemID)
        let nextIndex = (1..<items.count)
            .map { (currentIndex + $0) % items.count }
            .first { !sequentiallyFailedItemIDs.contains(items[$0].id) }
        guard let nextIndex else {
            isPlaying = false
            currentItemWasSequentiallyAdvanced = false
            errorMessage = "재생할 수 있는 다음 파일이 없습니다."
            return
        }
        move(to: nextIndex, sequentialAdvance: true)
    }

    private func beginDownloadInactivityWatchdog(
        generation: UUID,
        itemID: RemoteFileItem.ID
    ) {
        stopDownloadInactivityWatchdog()
        downloadInactivityGeneration = generation
        lastDownloadActivity = ContinuousClock.now
        let pollInterval = downloadInactivityPollInterval
        let inactivityTimeout = downloadInactivityTimeout
        downloadInactivityTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pollInterval)
                guard !Task.isCancelled, let self else { return }
                guard self.isCurrentLoad(generation, itemID: itemID),
                      self.downloadInactivityGeneration == generation,
                      let lastActivity = self.lastDownloadActivity else { return }
                if lastActivity.duration(to: ContinuousClock.now)
                    >= inactivityTimeout {
                    self.cancelActiveDownload(generation: generation)
                    self.downloadInactivityGeneration = nil
                    self.lastDownloadActivity = nil
                    self.downloadInactivityTask = nil
                    self.activeLoadGeneration = nil
                    self.isLoading = false
                    self.downloadProgress = nil
                    self.errorMessage = "20초 동안 다운로드가 진행되지 않았습니다. 네트워크 상태를 확인한 뒤 다시 시도해 주세요."
                    return
                }
            }
        }
    }

    private func stopDownloadInactivityWatchdog(generation: UUID? = nil) {
        if let generation, downloadInactivityGeneration != generation { return }
        downloadInactivityTask?.cancel()
        downloadInactivityTask = nil
        downloadInactivityGeneration = nil
        lastDownloadActivity = nil
    }

    private func clearActiveDownload(generation: UUID) {
        guard activeDownloadGeneration == generation else { return }
        activeDownloadTask = nil
        activeDownloadGeneration = nil
    }

    private func cancelActiveDownload(generation: UUID? = nil) {
        if let generation, activeDownloadGeneration != generation { return }
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        activeDownloadGeneration = nil
    }

    private func schedulePhotoAdvance() {
        photoAdvanceTask?.cancel()
        photoAdvanceTask = nil

        guard currentItem.isImage, image != nil, isPlaying, imageCount > 1 else { return }
        let expectedItemID = currentItem.id
        let interval = photoAdvanceInterval
        photoAdvanceStartedAt = Date()

        photoAdvanceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval.rawValue))
            guard !Task.isCancelled,
                  let self,
                  self.currentItem.id == expectedItemID,
                  self.isPlaying else { return }
            self.photoDidFinish()
        }
    }

    private func photoDidFinish() {
        let images = imageIndices
        guard images.count > 1,
              let currentPos = images.firstIndex(of: currentIndex) else { return }

        switch playbackMode {
        case .repeatOne:
            schedulePhotoAdvance()
        case .repeatAll:
            let nextPos = (currentPos + 1) % images.count
            move(to: images[nextPos], sequentialAdvance: true)
        case .shuffle:
            let remainingImages = images.filter { $0 != currentIndex }
            if let randomItemIndex = remainingImages.randomElement() {
                move(to: randomItemIndex, sequentialAdvance: true)
            } else {
                schedulePhotoAdvance()
            }
        case .once:
            if currentPos + 1 < images.count {
                move(to: images[currentPos + 1], sequentialAdvance: true)
            } else {
                isPlaying = false
                photoAdvanceTask?.cancel()
                photoAdvanceTask = nil
                photoAdvanceStartedAt = nil
            }
        }
    }

    private func replayCurrentVideo() {
        if let compatibilityPlayer {
            compatibilityPlayer.seek(to: 0)
            if isPlaying { compatibilityPlayer.play() }
            return
        }
        guard let player else { return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        if isPlaying {
            SharedMediaAudioSession.activatePlayback()
            player.play()
        }
    }

    private var videoDurationSeconds: Double? {
        if let compatibilityPlayer,
           compatibilityPlayer.durationSeconds > 0 {
            return compatibilityPlayer.durationSeconds
        }
        if let loadedVideoDurationSeconds, loadedVideoDurationSeconds > 0 {
            return loadedVideoDurationSeconds
        }
        guard let player,
              let duration = finiteSeconds(player.currentItem?.duration ?? .invalid),
              duration > 0 else { return nil }
        return duration
    }

    private func finiteSeconds(_ time: CMTime) -> Double? {
        let seconds = time.seconds
        return seconds.isFinite && !seconds.isNaN ? seconds : nil
    }

    private func isCurrentLoad(
        _ generation: UUID,
        itemID: RemoteFileItem.ID
    ) -> Bool {
        activeLoadGeneration == generation && currentItem.id == itemID
    }

    private func formatTime(_ seconds: Double) -> String {
        let value = max(Int(seconds.rounded(.down)), 0)
        let hours = value / 3_600
        let minutes = (value % 3_600) / 60
        let remainingSeconds = value % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%d:%02d", minutes, remainingSeconds)
    }
}

private struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
}

private enum RemoteImageDecoder {
    static func downsample(
        fileURL: URL,
        maximumPixelSize: Int
    ) async throws -> SendableCGImage {
        let decodeTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let result = try autoreleasepool {
                let sourceOptions = [
                    kCGImageSourceShouldCache: false
                ] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(
                    fileURL as CFURL,
                    sourceOptions
                ) else {
                    throw PreviewImageError.invalidImage
                }

                let thumbnailOptions = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
                ] as CFDictionary
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    thumbnailOptions
                ) else {
                    throw PreviewImageError.cannotCreateThumbnail
                }

                return SendableCGImage(image: thumbnail)
            }
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            try await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }
}

private enum PreviewImageError: LocalizedError, Sendable {
    case invalidImage
    case cannotCreateThumbnail

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            "지원되지 않거나 손상된 이미지입니다."
        case .cannotCreateThumbnail:
            "이미지 미리보기를 만들 수 없습니다."
        }
    }
}

@MainActor
private final class PreviewShareCoordinator: ObservableObject {
    @Published var preparedShare: PreviewPreparedShare?
    @Published var errorMessage: String?
    @Published private(set) var isPreparing = false

    private var task: Task<Void, Never>?
    private var operationID: UUID?

    func prepare(cachedURL: URL, originalFilename: String) {
        guard task == nil, preparedShare == nil else { return }
        let currentOperationID = UUID()
        operationID = currentOperationID
        isPreparing = true
        errorMessage = nil

        task = Task { [weak self] in
            do {
                let prepared = try await Self.stage(
                    cachedURL: cachedURL,
                    originalFilename: originalFilename,
                    operationID: currentOperationID
                )
                guard let self,
                      self.operationID == currentOperationID else {
                    await Self.removeDirectory(prepared.temporaryDirectoryURL)
                    return
                }
                self.preparedShare = prepared
                self.finish(operationID: currentOperationID)
            } catch is CancellationError {
                self?.finish(operationID: currentOperationID)
            } catch {
                guard let self,
                      self.operationID == currentOperationID else { return }
                self.errorMessage = error.localizedDescription
                self.finish(operationID: currentOperationID)
            }
        }
    }

    func shareSheetDidDismiss() {
        guard let directory = preparedShare?.temporaryDirectoryURL else { return }
        preparedShare = nil
        Task { await Self.removeDirectory(directory) }
    }

    func cancelAndCleanUp() {
        operationID = nil
        task?.cancel()
        task = nil
        isPreparing = false
        if let directory = preparedShare?.temporaryDirectoryURL {
            preparedShare = nil
            Task { await Self.removeDirectory(directory) }
        }
    }

    private func finish(operationID completedID: UUID) {
        guard operationID == completedID else { return }
        operationID = nil
        task = nil
        isPreparing = false
    }

    private static func stage(
        cachedURL: URL,
        originalFilename: String,
        operationID: UUID
    ) async throws -> PreviewPreparedShare {
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let fileManager = FileManager.default
            guard cachedURL.isFileURL,
                  fileManager.fileExists(atPath: cachedURL.path) else {
                throw PreviewShareError.cachedFileMissing
            }

            let root = fileManager.temporaryDirectory
                .appending(path: "NasFinderPreviewShares", directoryHint: .isDirectory)
                .appending(path: operationID.uuidString, directoryHint: .isDirectory)
            try fileManager.createDirectory(
                at: root,
                withIntermediateDirectories: true,
                attributes: [
                    .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
                ]
            )
            do {
                let filename = safeFilename(originalFilename, fallbackURL: cachedURL)
                let stagedURL = root.appending(path: filename, directoryHint: .notDirectory)
                do {
                    try fileManager.linkItem(at: cachedURL, to: stagedURL)
                } catch {
                    let source = try FileHandle(forReadingFrom: cachedURL)
                    defer { try? source.close() }
                    guard fileManager.createFile(atPath: stagedURL.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    let destination = try FileHandle(forWritingTo: stagedURL)
                    defer { try? destination.close() }
                    while true {
                        try Task.checkCancellation()
                        let data = try source.read(upToCount: 1_024 * 1_024) ?? Data()
                        guard !data.isEmpty else { break }
                        try destination.write(contentsOf: data)
                    }
                    try destination.synchronize()
                }
                try Task.checkCancellation()
                return PreviewPreparedShare(
                    fileURL: stagedURL,
                    temporaryDirectoryURL: root
                )
            } catch {
                try? fileManager.removeItem(at: root)
                throw error
            }
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func removeDirectory(_ url: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }.value
    }

    private nonisolated static func safeFilename(
        _ filename: String,
        fallbackURL: URL
    ) -> String {
        let basename = (filename as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !basename.isEmpty, basename != ".", basename != ".." {
            return basename
        }
        let fallback = fallbackURL.lastPathComponent
        return fallback.isEmpty ? "NasFinder File" : fallback
    }
}

private struct PreviewPreparedShare: Identifiable, Sendable {
    let id = UUID()
    let fileURL: URL
    let temporaryDirectoryURL: URL
}

private enum PreviewShareError: LocalizedError, Sendable {
    case cachedFileMissing

    var errorDescription: String? {
        "공유할 파일을 찾을 수 없습니다. 다시 시도해 주세요."
    }
}

private enum PreviewExternalPlaybackError: LocalizedError {
    case preparationInProgress
    case localFileUnavailable

    var errorDescription: String? {
        switch self {
        case .preparationInProgress:
            "파일을 준비하고 있습니다. 잠시 기다려 주세요."
        case .localFileUnavailable:
            "전체 파일을 받지 못했습니다. 네트워크를 확인한 뒤 다시 시도해 주세요."
        }
    }
}

private struct PreviewActivityView: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(
            activityItems: [fileURL],
            applicationActivities: nil
        )
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {}
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(
            _ controller: QLPreviewController,
            previewItemAt index: Int
        ) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - Mac external player chooser (separate from the preview)

/// One unplayable video handed to the chooser after its preview was closed. The chooser works on this
/// copy only, so a later preview or item change can never launch a stale item.
struct ExternalPlayerRequest {
    let item: RemoteFileItem
    let service: any RemoteFileService
    let localFileURL: URL?
}

/// Presents the player chooser as its own sheet on top of whatever is frontmost once the preview has
/// finished dismissing, so it never lives inside the dismissed preview.
@MainActor
final class ExternalPlayerChooserPresenter {
    static let shared = ExternalPlayerChooserPresenter()
    private weak var presented: UIViewController?
    private var presentTask: Task<Void, Never>?

    func present(_ request: ExternalPlayerRequest) {
        presentTask?.cancel()
        presentTask = Task { [weak self] in
            // Let the preview's own dismissal finish before presenting over the same stack.
            try? await Task.sleep(for: .milliseconds(450))
            for _ in 0..<20 {
                guard !Task.isCancelled else { return }
                if let top = Self.topViewController(), top.isBeingDismissed || top.transitionCoordinator != nil {
                    try? await Task.sleep(for: .milliseconds(100))
                } else {
                    break
                }
            }
            guard !Task.isCancelled, let self, let top = Self.topViewController() else { return }
            if let old = self.presented, old.presentingViewController != nil { old.dismiss(animated: false) }
            let host = UIHostingController(
                rootView: ExternalPlayerChooserView(request: request) { [weak self] in
                    self?.presented?.dismiss(animated: true)
                }
            )
            host.modalPresentationStyle = .formSheet
            host.preferredContentSize = CGSize(width: 520, height: 520)
            self.presented = host
            top.present(host, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

@MainActor
private final class ExternalPlayerChooserModel: ObservableObject {
    enum Route { case original, relay }

    @Published var message: String?
    @Published var isWorking = false
    private var task: Task<Void, Never>?
    let request: ExternalPlayerRequest

    init(request: ExternalPlayerRequest) { self.request = request }

    var installedPlayers: [ExternalPlayerHandoff.Player] {
        var players = ExternalPlayerHandoff.Player.allCases.filter { player in
            guard let probe = ExternalPlayerHandoff.installProbeURL(for: player) else { return false }
            return UIApplication.shared.canOpenURL(probe)
        }
        if request.localFileURL != nil { players.append(.systemDefault) }
        return players
    }

    var relayEligible: Bool {
        request.localFileURL == nil
            && LoopbackPlaybackRelayManager.eligibleSize(for: request.item, service: request.service) != nil
    }

    /// Address copy is offered only for a credential-free public original.
    var copyableAddress: String? {
        guard request.localFileURL == nil,
              case let .remoteURL(url) = request.service.externalPlaybackTarget(for: request.item) else { return nil }
        return ExternalPlayerHandoff.copyableText(for: url)
    }

    func cancel() { task?.cancel() }

    func open(_ player: ExternalPlayerHandoff.Player, route: Route, finish: @escaping () -> Void) {
        guard !isWorking else { return }
        message = nil
        isWorking = true
        let request = request
        task = Task { [weak self] in
            // The handoff address (possibly session-bearing) lives only in this task's locals.
            let result: (URL?, String?)
            do {
                result = try await Self.handoffURL(player: player, route: route, request: request)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.isWorking = false
                self.message = error.localizedDescription
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard let handoff = result.0 else {
                self.isWorking = false
                self.message = result.1
                return
            }
            let opened = await withCheckedContinuation { continuation in
                UIApplication.shared.open(handoff, options: [:]) { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return }
            if opened {
                finish()
            } else {
                self.isWorking = false
                self.message = "\(player.title) 앱을 열지 못했습니다. 설치되어 있지 않거나 이 항목을 받을 수 없을 수 있습니다."
            }
        }
    }

    private static let localOnlyNotice = "시스템 기본 앱은 이 Mac에 있는 파일만 열 수 있습니다. IINA나 무비스트 Pro를 선택해 주세요."

    /// Returns the URL to open, or nil plus the explanation to show.
    private static func handoffURL(
        player: ExternalPlayerHandoff.Player,
        route: Route,
        request: ExternalPlayerRequest
    ) async throws -> (URL?, String?) {
        if let local = request.localFileURL {
            let url = ExternalPlayerHandoff.handoffURL(player: player, source: local)
            return (url, url == nil ? ExternalPlayerHandoff.unsafeAddressReason : nil)
        }
        guard player != .systemDefault else { return (nil, localOnlyNotice) }

        if route == .relay {
            guard LoopbackPlaybackRelayManager.eligibleSize(for: request.item, service: request.service) != nil else {
                return (nil, "이 항목은 임시 로컬 중계로 열 수 없습니다.")
            }
            let relay = try await LoopbackPlaybackRelayManager.shared.relayURL(for: request.item, service: request.service)
            let url = ExternalPlayerHandoff.handoffURL(player: player, source: relay)
            return (url, url == nil ? ExternalPlayerHandoff.unsafeAddressReason : nil)
        }

        switch request.service.externalPlaybackTarget(for: request.item) {
        case let .localFile(file):
            return (ExternalPlayerHandoff.handoffURL(player: player, source: file), nil)
        case let .remoteURL(original), let .remoteURLRequiresPlayerLogin(original):
            let url = ExternalPlayerHandoff.handoffURL(player: player, source: original)
            return (url, url == nil ? ExternalPlayerHandoff.unsafeAddressReason : nil)
        case let .unavailable(reason):
            // NAS login-session original: only for the player the user just chose.
            if let session = try await request.service.authenticatedOriginalHandoff(for: request.item) {
                let url = ExternalPlayerHandoff.sessionHandoffURL(
                    player: player,
                    session: session,
                    item: request.item,
                    connection: request.service.connection
                )
                return (url, url == nil ? "NAS 원본 주소를 확인하지 못해 넘기지 않았습니다." : nil)
            }
            return (nil, reason)
        }
    }
}

private struct ExternalPlayerChooserView: View {
    @StateObject private var model: ExternalPlayerChooserModel
    let finish: () -> Void

    init(request: ExternalPlayerRequest, finish: @escaping () -> Void) {
        _model = StateObject(wrappedValue: ExternalPlayerChooserModel(request: request))
        self.finish = finish
    }

    var body: some View {
        let players = model.installedPlayers
        VStack(alignment: .leading, spacing: 16) {
            Label("이 앱에서 재생할 수 없는 영상입니다", interfaceSystemImage: "play.slash")
                .porcelainFont(.section, weight: .semibold)
            Text(model.request.item.name)
                .porcelainFont(.tile)
                .foregroundStyle(PorcelainMetrics.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            Text("이 Mac에 설치된 플레이어를 고르면 바로 넘겨 재생합니다.")
                .porcelainFont(.tile)

            if players.isEmpty {
                Text("IINA나 무비스트 Pro를 찾지 못했습니다. 설치한 뒤 다시 열어 주세요.")
                    .porcelainFont(.body)
                    .foregroundStyle(PorcelainMetrics.secondary)
            }
            ForEach(players) { player in
                Button("\(player.title)에서 열기") { model.open(player, route: .original, finish: finish) }
                    .buttonStyle(PorcelainProminentButtonStyle())
                    .disabled(model.isWorking)
            }

            if model.relayEligible, players.contains(where: { $0 != .systemDefault }) {
                Divider()
                Text("대체 방법: 이 Mac 안의 임시 중계 주소(원본 NAS 주소가 아닙니다)")
                    .porcelainFont(.body)
                    .foregroundStyle(PorcelainMetrics.secondary)
                ForEach(players.filter { $0 != .systemDefault }) { player in
                    Button("임시 중계로 \(player.title)에서 열기") { model.open(player, route: .relay, finish: finish) }
                        .buttonStyle(.bordered)
                        .disabled(model.isWorking)
                }
            }

            if let address = model.copyableAddress {
                Button("재생 주소 복사") {
                    UIPasteboard.general.string = address
                    model.message = "재생 주소를 복사했습니다. 로그인 정보는 포함되지 않습니다."
                }
                .buttonStyle(.bordered)
            }

            if model.isWorking { ProgressView() }
            if let message = model.message {
                Text(message)
                    .porcelainFont(.body)
                    .foregroundStyle(PorcelainMetrics.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("닫기") { model.cancel(); finish() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PorcelainMetrics.paper)
        .onDisappear { model.cancel() }
    }
}
