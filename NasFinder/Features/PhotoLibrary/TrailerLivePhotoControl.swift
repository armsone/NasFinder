import AVFoundation
import Photos
import SwiftUI
import UniformTypeIdentifiers

struct TrailerLivePhotoControl: View {
    let assetID: String
    let source: VideoTrailerSource
    @Binding var sources: [VideoTrailerSource]
    @Binding var scenes: [TrailerEditScene]?
    @State private var available = false
    @State private var work: Task<Void, Never>?
    @State private var problem: String?

    nonisolated private static func asset(_ id: String) -> PHAsset? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              asset.mediaSubtypes.contains(.photoLive) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard resources.contains(where: { $0.type == .photo || $0.type == .fullSizePhoto }),
              resources.contains(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }) else { return nil }
        return asset
    }

    nonisolated static func verifiedIdentifier(_ id: String) -> String? { asset(id)?.localIdentifier }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if available {
                HStack {
                    let count = scenes?.filter { $0.sourceID == source.id }.count ?? 1
                    Menu {
                        Button("대표 사진 사용") { change(toVideo: false) }
                        Button("동영상 사용") { change(toVideo: true) }
                    } label: {
                        let choice = source.livePhotoChoice.map { $0 == "video" ? "동영상" : "대표 사진" } ?? "자동"
                        Label("Live Photo · \(choice)", systemImage: "livephoto")
                    }
                    .disabled(work != nil)
                    if count > 1 { Text("같은 재료 \(count)장면").font(.caption).foregroundStyle(.secondary) }
                    if let work { ProgressView(); Button("취소") { work.cancel() } }
                }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.secondary) }
        }
        .task(id: assetID) { available = Self.verifiedIdentifier(assetID) != nil }
        .onDisappear { work?.cancel() }
    }

    private func change(toVideo: Bool) {
        let choice = toVideo ? "video" : "still"
        guard work == nil, source.livePhotoChoice != choice else { return }
        let currentURL = source.url
        guard let initial = scenes else { return }
        problem = nil
        work = Task { @MainActor in
            defer { work = nil }
            do {
                let pair = try await Self.replacement(assetID: assetID, source: source, scenes: initial, video: toVideo)
                guard !Task.isCancelled, scenes == initial,
                      let index = sources.firstIndex(where: { $0.id == source.id && $0.url == currentURL }) else {
                    try? FileManager.default.removeItem(at: pair.source.url)
                    return
                }
                sources[index] = pair.source
                scenes = pair.scenes
            } catch is CancellationError { }
            catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    static func replacement(assetID: String, source: VideoTrailerSource, scenes: [TrailerEditScene], video toVideo: Bool) async throws
        -> (source: VideoTrailerSource, scenes: [TrailerEditScene]) {
        guard let asset = Self.asset(assetID) else { throw ChangeError.unavailable }
        let previousURL = source.url
        let choice = toVideo ? "video" : "still"
        let temporary: URL
        if toVideo { temporary = try await LocalPhotoLibraryCalendarService.exportPairedVideo(for: asset) }
        else { temporary = try await LocalPhotoLibraryCalendarService.exportOriginal(for: asset).url }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        let analysis: AudioAnalysisResult
        let duration: Double
        if toVideo {
            let video = AVURLAsset(url: temporary)
            duration = try await video.load(.duration).seconds
            guard duration.isFinite, duration >= 1.0 / 30.0,
                  let track = try await video.loadTracks(withMediaType: .video).first,
                  try await track.load(.isDecodable) else { throw ChangeError.unavailable }
            analysis = try await AudioAnalysisService.analyze(url: temporary, bucketCount: 192)
        } else {
            _ = try VideoTrailerImageClip.imageSize(at: temporary)
            duration = 4
            analysis = AudioAnalysisResult(waveform: [], peakTime: 0, highlightSource: .fallback)
        }
        try Task.checkCancellation()
        var edits = scenes
        for i in edits.indices where edits[i].sourceID == source.id {
            if toVideo, edits[i].start + edits[i].length > duration + 0.001 {
                guard !edits[i].automationProtected, !edits[i].manual.contains(.timing),
                      (edits[i].actionEnd ?? 0) <= duration else { throw ChangeError.protectedTime }
                edits[i].start = min(edits[i].start, max(0, duration - edits[i].length))
                edits[i].length = min(edits[i].length, duration - edits[i].start)
            }
        }
        // Keep both the previous source (undo) and this replacement inside this editor's workspace.
        let next = previousURL.deletingLastPathComponent()
            .appendingPathComponent("live-\(UUID().uuidString)").appendingPathExtension(temporary.pathExtension)
        try FileManager.default.moveItem(at: temporary, to: next)
        let current = source
        let name = URL(fileURLWithPath: current.name).deletingPathExtension().lastPathComponent + "." + next.pathExtension
        let updated = VideoTrailerSource(id: current.id, name: name, url: next,
            plan: VideoTrailerPlan(analysis: analysis, duration: duration), isImage: !toVideo,
            contentTypeIdentifier: UTType(filenameExtension: next.pathExtension)?.identifier,
            captureDate: current.captureDate, imageDurationRatio: current.imageDurationRatio,
            imageDurationPolicyVersion: current.imageDurationPolicyVersion, isImportant: current.isImportant,
            livePhotoID: assetID, livePhotoChoice: choice, photoGroup: current.photoGroup)
        return (updated, edits)
    }

    private enum ChangeError: LocalizedError {
        case unavailable, protectedTime
        var errorDescription: String? {
            switch self {
            case .unavailable: "Live Photo의 원본 동영상을 열 수 없습니다."
            case .protectedTime: "원본 동영상이 설정한 장면 구간보다 짧습니다. 장면 길이와 보호 구간을 먼저 확인하세요."
            }
        }
    }
}
