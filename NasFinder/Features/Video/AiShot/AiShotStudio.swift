import SwiftUI
import AVFoundation
import AVKit
import UniformTypeIdentifiers

/// 한 번의 촬영 세션을 기존 편집본에 기록한다. 제외한 후보의 원본도 편집본 안에 남는다.
@MainActor
final class AiShotStudioModel: ObservableObject {
    private(set) var id = UUID()
    let isPrivate = PrivacyMode.currentlyActive
    @Published private(set) var waiting: [AiShotPendingTrim] = []
    private static var claimed = Set<UUID>()
    var hasUnsaved: Bool { !unsaved.isEmpty }
    private static var failed: [UUID: AiShotStudioModel] = [:]
    private var lastCaptureKey: String { isPrivate ? "nasfinder.aishot.lastPrivateProject" : "nasfinder.aishot.lastProject" }

    static func newSession() -> AiShotStudioModel {
        failed.values.first { $0.isPrivate == PrivacyMode.currentlyActive } ?? AiShotStudioModel()
    }

    func lastCapture(in projects: TrailerProjectStore) -> TrailerProjectRecord? {
        guard isPrivate == PrivacyMode.currentlyActive,
              let raw = UserDefaults.standard.string(forKey: lastCaptureKey), let lastID = UUID(uuidString: raw),
              let previous = projects.records[lastID], (previous.isPrivate == true) == isPrivate,
              !previous.sources.isEmpty else { return nil }
        return previous
    }

    func resume(_ previous: TrailerProjectRecord) {
        guard record == nil, pending == 0, !hasUnsaved, isPrivate == PrivacyMode.currentlyActive,
              (previous.isPrivate == true) == isPrivate else { return }
        id = previous.id
        record = previous
    }

    func refreshOpenRecord(_ records: [UUID: TrailerProjectRecord]) {
        guard let record, pending == 0, let latest = records[id], latest.revision > record.revision,
              isPrivate == PrivacyMode.currentlyActive, (latest.isPrivate == true) == isPrivate else { return }
        self.record = latest
    }

    init() { refreshWaiting() }
    func refreshWaiting() { waiting = AiShotPendingTrim.list(isPrivate: isPrivate) }

    func processWaiting(discard: Bool = false) {
        guard isPrivate == PrivacyMode.currentlyActive else { return }
        let items = waiting
        error = nil
        enqueue {
            for item in items where Self.claimed.insert(item.id).inserted {
                defer { Self.claimed.remove(item.id) }
                do {
                    let committed = TrailerProjectStore.shared.records.values.contains { record in
                        record.sources.contains { $0.file == "media/" + item.mediaName }
                    }
                    if !discard && !committed {
                        let cut = try await item.retry()
                        try await self.append(cut)
                    }
                    try item.discard()
                } catch { self.error = "대기 중인 촬영 구간을 처리할 수 없습니다. " + error.localizedDescription }
            }
            self.refreshWaiting()
        }
    }
    @Published private(set) var record: TrailerProjectRecord?
    @Published private(set) var pending = 0
    @Published var error: String?
    private var tail: Task<Void, Never>?
    private var unsaved: [AiShotResult] = []

    var selectedCount: Int { record?.scenes?.filter { !$0.excluded }.count ?? 0 }

    func receive(_ result: AiShotResult) {
        enqueue {
            do { try await self.append(result) }
            catch {
                do {
                    _ = try AiShotPendingTrim.retain(recording: result.url, trigger: result.triggerTime, timing: .normal,
                                                     kind: result.kind, isPrivate: self.isPrivate, alreadyTrimmed: true)
                    self.refreshWaiting()
                    self.error = "감지한 장면을 보관했습니다. 다시 시도하면 작품에 담습니다."
                } catch {
                    self.unsaved.append(result)
                    Self.failed[self.id] = self
                    self.error = "촬영한 파일을 작품에 보관하지 못했습니다. " + error.localizedDescription
                }
            }
        }
    }

    func retry() {
        let remaining = unsaved
        unsaved.removeAll()
        error = nil
        for result in remaining { receive(result) }
    }

    func setIncluded(_ sourceID: Int, included: Bool) {
        enqueue {
            guard var next = self.record,
                  let index = next.scenes?.firstIndex(where: { $0.sourceID == sourceID }) else { return }
            next.scenes?[index].excluded = !included
            next.scenes?[index].manual.insert(.exclusion)
            do { try await self.commit(next, files: [:]) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func enqueue(_ body: @escaping @MainActor () async -> Void) {
        let previous = tail
        pending += 1
        tail = Task { @MainActor in
            await previous?.value
            await body()
            pending -= 1
            if pending == 0, !hasUnsaved { Self.failed[id] = nil }
        }
    }

    private func append(_ result: AiShotResult) async throws {
        let asset = AVURLAsset(url: result.url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, result.triggerTime.isFinite,
              !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        let trigger = min(duration, max(0, result.triggerTime))
        let now = Date()
        var next = record ?? TrailerProjectRecord(
            id: id, customTitle: "AiShot · " + now.formatted(.dateTime.locale(Locale(identifier: "ko_KR")).month().day().hour().minute()),
            generalMovie: true, mode: "trailer", createdAt: now, updatedAt: now, revision: 0, sources: [],
            nextSourceID: 0, removedSourceIDs: [], skippedSourceIDs: [], knownSourceIDs: [],
            photosAnalyzed: true, total: 0, clipLength: duration,
            aspectRatio: nil, music: nil, scenes: [], nextSceneID: 0, selectedSceneID: 0,
            outputFile: nil, outputMode: nil, showedSettings: true, linkedCollectionVideoIDs: [],
            isPrivate: isPrivate ? true : nil, anchorsMigrated: true)
        let index = next.nextSourceID
        let name = "AiShot " + String(index + 1) + "." + result.url.pathExtension
        next.sources.append(.init(id: index, name: name, file: "", isImage: false, duration: duration,
            contentTypeIdentifier: AVFileType.mov.rawValue, captureDate: now, imageDurationRatio: 1,
            waveform: [], peakTime: trigger, peakTimes: [trigger],
            highlightSource: result.kind == .impact ? ClipHighlightSource.audio.rawValue : ClipHighlightSource.visualMotion.rawValue,
            audioAvailability: hasAudio ? ClipAudioAvailability.present.rawValue : ClipAudioAvailability.noTrack.rawValue,
            highlightAnalyzed: true,
            verifiedPeakTimes: result.kind == .impact ? [trigger] : [], transientTimes: []))
        // 카메라가 앞뒤 구간을 이미 잘라 냈다. 사용자가 장면을 직접 다듬기 전까지 이 창과 채택 상태를 지킨다.
        next.scenes?.append(TrailerEditScene(id: next.nextSceneID, sourceID: index, start: 0, length: duration,
            actionStart: 0, actionEnd: duration, manual: [.timing, .exclusion]))
        next.knownSourceIDs.append(index)
        next.nextSourceID += 1
        next.nextSceneID += 1
        try await commit(next, files: [index: result.url])
        try? FileManager.default.removeItem(at: result.url)
    }

    private func commit(_ state: TrailerProjectRecord, files: [Int: URL]) async throws {
        var next = state
        next.total = next.scenes?.filter { !$0.excluded }.reduce(0) { $0 + $1.length } ?? 0
        next.selectedSceneID = next.scenes?.first(where: { !$0.excluded })?.id
        next.revision += 1
        next.updatedAt = Date()
        let store = TrailerProjectStore.shared
        guard await store.saveNow(.init(record: next, stagedFiles: files, musicFile: nil, outputFile: nil)),
              let committed = store.records[id] else { throw CocoaError(.fileWriteUnknown) }
        record = committed
        UserDefaults.standard.set(id.uuidString, forKey: lastCaptureKey)
        TrailerDraftStore.shared.suspend(TrailerDraftStore.entry(from: committed))
    }
}

struct AiShotStudioView: View {
    var startInCamera = false
    var onExit: (() -> Void)? = nil
    let open: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var studio = AiShotStudioModel.newSession()
    @ObservedObject private var projects = TrailerProjectStore.shared
    @State private var capturing = false
    @State private var beganCapture = false
    @State private var exitAfterCapture = false
    @State private var preview: Preview?
    @State private var extracting = false
    @State private var pickingMovie = false
    @State private var detection: Task<Void, Never>?
    @State private var confirmingDiscard = false
    @State private var handledCameraStart = false

    private func exitStudio() { if let onExit { onExit() } else { dismiss() } }

    private func beginCapture() {
        #if targetEnvironment(macCatalyst)
        guard AVCaptureDevice.default(for: .video) != nil else {
            studio.error = "사용할 카메라가 없습니다. Mac에 카메라를 연결하거나 동영상에서 첫 스윙을 찾아보세요."
            return
        }
        #endif
        beganCapture = true
        capturing = true
    }
    private struct Preview: Identifiable { let url: URL; var id: URL { url } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 8) {
                    Button { exitStudio() } label: {
                        Label("AiShot 나가기", systemImage: "rectangle.portrait.and.arrow.right")
                            .font(.headline).padding(.horizontal, 12).frame(minHeight: 44)
                            .background(MoviePalette.mist, in: Capsule())
                    }.accessibilityLabel("AiShot 나가기").tint(MoviePalette.teal)
                    Text("AiShot").font(.largeTitle.bold()).foregroundStyle(MoviePalette.ink)
                }
                Text("스윙 전후를 담고, 영화에 넣을 장면을 고르세요.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button(action: beginCapture) {
                    MovieActionCard(title: "촬영 시작", subtitle: "타격 소리 · 스윙과 퍼팅 동작 감지", symbol: "video.fill", movie: true)
                }.buttonStyle(.plain).accessibilityLabel("촬영 시작")
                #if targetEnvironment(macCatalyst)
                Button("동영상에서 첫 스윙 찾기", systemImage: "film.stack") { pickingMovie = true }
                    .disabled(extracting)
                if detection != nil { Button("찾기 취소") { detection?.cancel() } }
                #endif
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("-NasFinderAiShotFixture") {
                    Button("확인용 촬영 재생") {
                        extracting = true
                        Task {
                            do {
                                let name = "NF2430-AiShot-control.mp4"
                                let file = URL.documentsDirectory.appendingPathComponent(name)
                                let result = try await AiShotCameraController.detectRecordedSwing(at: file)
                                studio.receive(result)
                            } catch { studio.error = error.localizedDescription }
                            extracting = false
                        }
                    }.disabled(extracting || studio.pending > 0)
                }
                #endif
                HStack {
                    Text("촬영 후보").font(.headline)
                    Spacer()
                    if let record = studio.record { Text("\(studio.selectedCount)/\(record.sources.count) 채택").font(.subheadline.monospacedDigit()) }
                }
                if let record = studio.record {
                    ForEach(record.sources, id: \.id) { source in
                        let scene = record.scenes?.first { $0.sourceID == source.id }
                        let selected = scene?.excluded == false
                        HStack(spacing: 12) {
                            Button {
                                if let url = TrailerProjectStore.shared.fileURL(source.file, id: record.id) { preview = Preview(url: url) }
                            } label: {
                                AiShotCandidateThumbnail(url: TrailerProjectStore.shared.fileURL(source.file, id: record.id), seconds: source.peakTime)
                            }.accessibilityLabel("\(source.name) 미리보기")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(source.name).font(.headline)
                                Text(String(format: "기준 %.1f초 · 사용 구간 %.1f–%.1f초", source.peakTime, scene?.actionStart ?? 0, scene?.actionEnd ?? source.duration))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { studio.setIncluded(source.id, included: !selected) } label: {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .frame(width: 44, height: 44).font(.title2)
                            }.tint(MoviePalette.teal)
                                .accessibilityLabel("\(source.name) \(selected ? "채택 해제" : "채택")")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                        }.padding(.horizontal, 12).padding(.vertical, 6)
                        .background(MoviePalette.surface, in: RoundedRectangle(cornerRadius: 12))
                    }
                    Button { open(record.id) } label: {
                        Label("선택한 장면으로 초안 열기", systemImage: "film.stack")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).tint(MoviePalette.teal)
                        .disabled(studio.selectedCount == 0 || studio.pending > 0)
                } else {
                    Text("촬영을 마치면 감지한 장면이 여기에 나타납니다.").font(.subheadline).foregroundStyle(.secondary)
                    if !beganCapture, let previous = studio.lastCapture(in: projects) {
                        Button("이전 촬영 후보 열기", systemImage: "clock.arrow.circlepath") { studio.resume(previous) }
                            .disabled(studio.pending > 0 || extracting)
                    }
                }
                if !studio.waiting.isEmpty {
                    Text("구간 처리 대기 " + String(studio.waiting.count) + "개").font(.headline)
                    Text("선택한 앞뒤 구간만 잘라 작품에 담습니다.").font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button("구간 자르기 다시 시도") { studio.processWaiting() }
                        Spacer()
                        Button("대기 촬영 버리기", role: .destructive) { confirmingDiscard = true }
                    }.disabled(studio.pending > 0)
                }
                if studio.pending > 0 || extracting { ProgressView("장면 준비 중") }
                if let error = studio.error {
                    Text(error).font(.footnote)
                    if studio.hasUnsaved { Button("보관 다시 시도") { studio.retry() } }
                }
            }.padding(20).frame(maxWidth: MacUIScale.isMac ? 1120 : 720, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(MoviePalette.paper).navigationTitle("AiShot").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            studio.refreshWaiting()
            if startInCamera && !handledCameraStart { handledCameraStart = true; beginCapture() }
        }
        .onReceive(projects.$records) { studio.refreshOpenRecord($0) }
        .fullScreenCover(isPresented: $capturing, onDismiss: {
            if exitAfterCapture { exitAfterCapture = false; exitStudio() }
            else { studio.refreshWaiting() }
        }) {
            AiShotCaptureView(isPrivate: studio.isPrivate, processingIssue: { message in
                studio.error = message
                studio.refreshWaiting()
            }, captured: { [studio] in studio.receive($0) }, close: { destination in
                exitAfterCapture = destination == .exit
                capturing = false
            })
        }
        .confirmationDialog("대기 중인 촬영 원본을 버릴까요?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("대기 촬영 버리기", role: .destructive) { studio.processWaiting(discard: true) }
            Button("취소", role: .cancel) {}
        }
        .sheet(item: $preview) { item in AiShotClipPreview(url: item.url) }
        #if targetEnvironment(macCatalyst)
        .fileImporter(isPresented: $pickingMovie, allowedContentTypes: [.movie], allowsMultipleSelection: false) { selection in
            guard let url = try? selection.get().first else { return }
            extracting = true
            detection = Task {
                defer { extracting = false; detection = nil }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let result = try await AiShotCameraController.detectRecordedSwing(at: url)
                    if Task.isCancelled { try? FileManager.default.removeItem(at: result.url); return }
                    studio.receive(result)
                } catch is CancellationError { }
                catch { if !Task.isCancelled { studio.error = error.localizedDescription } }
            }
        }
        .onDisappear { detection?.cancel() }
        #endif
    }
}

private struct AiShotCandidateThumbnail: View {
    let url: URL?
    let seconds: Double
    @State private var thumbnail: UIImage?
    var body: some View {
        ZStack {
            MoviePalette.mist
            if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFill() }
            Image(systemName: "play.circle.fill").font(.title3)
                .foregroundStyle(.white).shadow(radius: 2)
        }.frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            thumbnail = await trailerDraftThumbnail(url: url, isImage: false, maxPixelSize: 180, seconds: seconds)
        }
    }
}

private struct AiShotClipPreview: View {
    @State private var player: AVPlayer
    @Environment(\.dismiss) private var dismiss
    init(url: URL) { _player = State(initialValue: AVPlayer(url: url)) }
    var body: some View {
        NavigationStack {
            VideoPlayer(player: player).onAppear { player.play() }.onDisappear { player.pause() }
                .navigationTitle("촬영 후보").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("닫기") { dismiss() } }
        }
    }
}
