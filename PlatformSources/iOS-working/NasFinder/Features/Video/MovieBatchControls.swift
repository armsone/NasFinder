import SwiftUI

struct MovieBatchWindow: Codable, Equatable, Sendable {
    let start: Double
    let length: Double
    let actionStart: Double?
    let actionEnd: Double?

    init(_ scene: TrailerEditScene) {
        start = scene.start
        length = scene.length
        actionStart = scene.actionStart
        actionEnd = scene.actionEnd
    }

    func restoring(_ scene: TrailerEditScene) -> TrailerEditScene {
        var restored = scene
        restored.start = start
        restored.length = length
        restored.actionStart = actionStart
        restored.actionEnd = actionEnd
        restored.batchRange = nil
        restored.batchWindows = nil
        return restored
    }
}

enum MovieBatchRange: String, CaseIterable {
    case full = "모든 영상 전체 사용"
    case selected = "모든 영상 선택 구간 사용"
    case one = "모든 영상 한 컷"
    case divided = "모든 영상 장면별 분할"

    func apply(sources: [VideoTrailerSource], clipLength: Double, scenes: inout [TrailerEditScene], nextID: inout Int) -> Int {
        var changed = 0
        for source in sources where !source.isImage && source.duration >= 1.0 / 30 {
            let originals = scenes.filter { $0.sourceID == source.id }
            guard let first = originals.first, originals.allSatisfy({
                $0.manual.isEmpty && !$0.excluded && $0.adjustments == nil
            }) else { continue }
            let saved = originals.compactMap(\.batchWindows).first ?? originals.map(MovieBatchWindow.init)
            let baseline = saved.enumerated().map { index, window in
                window.restoring(index < originals.count ? originals[index] : first)
            }
            let seeded = VideoTrailerBatchPlan.actionSeed(sources: [source], clipLength: clipLength)
            var desired = self == .full || self == .one ? [first] : seeded
            guard !desired.isEmpty else { continue }
            if self == .full || self == .one {
                let anchorStart = baseline.compactMap(\.actionStart).min()
                let anchorEnd = baseline.compactMap(\.actionEnd).max()
                let start = anchorStart ?? first.start
                let end = anchorEnd ?? start
                let length = self == .full ? source.duration : min(source.duration, max(clipLength, end - start))
                desired[0].length = length
                desired[0].start = self == .full ? 0 : min(max(0, start - max(0, length - (end - start)) / 2), source.duration - length)
                desired[0].actionStart = anchorStart
                desired[0].actionEnd = anchorEnd
            } else if self == .selected {
                desired = baseline
            }
            for i in desired.indices {
                let previous = i < originals.count ? originals[i] : first
                desired[i].batchRange = rawValue
                desired[i].batchWindows = i == 0 ? saved : nil
                desired[i].caption = previous.caption
                desired[i].muted = previous.muted
                desired[i].volume = previous.volume
                desired[i].fitsFrame = previous.fitsFrame
                desired[i].offsetX = previous.offsetX
                desired[i].offsetY = previous.offsetY
                if i < originals.count { desired[i].id = originals[i].id }
                else { desired[i].id = nextID; nextID += 1 }
            }
            guard desired != originals else { continue }
            var j = 0
            let last = originals.last?.id
            scenes = scenes.flatMap { old -> [TrailerEditScene] in
                guard old.sourceID == source.id else { return [old] }
                guard j < desired.count else { return [] }
                if old.id == last { return Array(desired[j...]) }
                defer { j += 1 }
                return [desired[j]]
            }
            changed += 1
        }
        return changed
    }
}

struct MovieBatchControls: View {
    @Binding var sources: [VideoTrailerSource]
    @Binding var scenes: [TrailerEditScene]?
    @Binding var nextID: Int
    let clipLength: Double
    let changed: () -> Void
    @State private var work: Task<Void, Never>?
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Menu("클립 일괄 설정", systemImage: "rectangle.stack.badge.gearshape") {
                    if sources.contains(where: { !$0.isImage }) {
                        ForEach(MovieBatchRange.allCases, id: \.self) { action in
                            Button(action.rawValue) {
                                guard var updated = scenes else { return }
                                let count = action.apply(sources: sources, clipLength: clipLength, scenes: &updated, nextID: &nextID)
                                if count > 0 { scenes = updated; changed() }
                                notice = count > 0 ? "영상 " + String(count) + "개에 적용했습니다." : "이미 같은 설정이거나 직접 편집한 장면입니다."
                            }
                        }
                    }
                    if sources.contains(where: { $0.livePhotoID != nil }) {
                        Button("모든 Live Photo 대표 사진 사용") { changeLive(video: false) }
                        Button("모든 Live Photo 동영상 사용") { changeLive(video: true) }
                    }
                }.disabled(work != nil)
                if let work { ProgressView(); Button("취소") { work.cancel() } }
            }
            if let notice { Text(notice).font(.caption2).foregroundStyle(.secondary) }
        }.font(.caption).tint(MoviePalette.teal).onDisappear { work?.cancel() }
    }

    private func changeLive(video: Bool) {
        guard work == nil, let originalScenes = scenes else { return }
        let originalURLs = sources.map(\.url)
        var updated = sources
        var edits = originalScenes
        work = Task { @MainActor in
            defer { work = nil }
            var copies: [URL] = []
            var skipped = 0
            defer { for url in copies { try? FileManager.default.removeItem(at: url) } }
            for i in updated.indices {
                guard !Task.isCancelled else { return }
                let src = updated[i]
                guard let assetID = src.livePhotoID, src.livePhotoChoice != (video ? "video" : "still") else { continue }
                guard edits.filter({ $0.sourceID == src.id }).allSatisfy({ !$0.timingProtected }) else { skipped += 1; continue }
                do {
                    let pair = try await TrailerLivePhotoControl.replacement(assetID: assetID, source: src, scenes: edits, video: video)
                    updated[i] = pair.source
                    edits = pair.scenes
                    copies.append(pair.source.url)
                } catch { skipped += 1 }
            }
            guard !Task.isCancelled, originalURLs == sources.map(\.url), scenes == originalScenes else { return }
            guard !copies.isEmpty else { notice = "바꿀 수 있는 Live Photo 원본이 없습니다."; return }
            let count = copies.count
            copies.removeAll()
            sources = updated
            scenes = edits
            changed()
            notice = String(count) + "개 변경" + (skipped == 0 ? "" : " · 원본 또는 직접 편집한 구간 " + String(skipped) + "개 유지")
        }
    }
}
