import AVFoundation
import HanAIApple
import ImageIO
import OSLog
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

// Adapter for the two analysis sources shared directly with HanClip.
enum MediaError: LocalizedError {
    case videoTrackUnavailable
    var errorDescription: String? { "분석할 수 있는 영상 트랙이 없습니다." }
}

private enum TrailerError: LocalizedError {
    case exportUnavailable, exportFailed, noUsableSources, outputMissing, intermediateInvalid, musicTooShortForCards, voiceoverMissing, manualSceneUnreadable, requestedVideoDurationMismatch
    var errorDescription: String? {
        switch self {
        case .requestedVideoDurationMismatch: "저장한 영상의 길이가 설정한 영화 시간과 다릅니다. 원본 영상을 다시 연결하고 저장해 주세요."
        case .manualSceneUnreadable: "직접 고친 장면의 원본을 읽을 수 없어 영상을 완성하지 못했습니다. 프로젝트와 원본은 그대로이니 원본을 다시 가져오거나 그 장면을 직접 빼 주세요."
        case .voiceoverMissing: "음성 해설 파일을 찾을 수 없어 영상을 만들지 못했습니다. 해설을 다시 가져오거나 지워 주세요."
        case .intermediateInvalid: "만든 중간 영상을 읽지 못했습니다. 다시 시도해 주세요."
        case .exportUnavailable: "이 영상 형식으로 예고편을 만들 수 없습니다."
        case .exportFailed: "예고편을 만들지 못했습니다. 다시 시도해 주세요."
        case .noUsableSources: "예고편으로 만들 수 있는 사진이나 영상이 없습니다."
        case .outputMissing: "완성한 예고편 파일이 작업 폴더에서 사라졌습니다. 다시 시도해 주세요."
        case .musicTooShortForCards: "음악 길이가 시작/마지막 화면보다 짧습니다. 화면 시간을 줄이거나 음악을 더 반복해 주세요."
        }
    }
}

/// One finished intermediate clip and the scenes it really contains. `hasOriginalSound`
/// is false for a clip rebuilt from a still frame, which carries no original sound.
private struct TrailerRenderedClip {
    let url: URL
    let scenes: [VideoTrailerScene]
    let hasOriginalSound: Bool
}

/// Domain/code chain of an error for logs and the failure message. Never includes
/// file names or paths, only the NSError identifiers needed to diagnose a failure.
private func trailerErrorChain(_ error: Error) -> String {
    var parts: [String] = []
    var current: NSError? = error as NSError
    while let value = current, parts.count < 4 {
        parts.append("\(value.domain) \(value.code)")
        current = value.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return parts.joined(separator: " ← ")
}

/// Four printable characters of a media format code ("mp3 ", "aac "), otherwise its number.
private func trailerFourCC(_ code: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
    return bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F } ? String(decoding: bytes, as: UTF8.self) : String(code)
}

private extension View {
    /// 편집 단추 한 칸. `compact`(iPhone 재생 줄 안)는 줄 폭에 맞춰 26~30pt로 줄고 높이는 줄과 같은 40pt이며, 그 밖은 기존 고정 칸이다.
    @ViewBuilder
    func sceneToolCell(compact: Bool, size: CGSize) -> some View {
        if compact {
            frame(minWidth: 26, maxWidth: 30).frame(height: 40)
        } else {
            frame(width: size.width, height: size.height)
        }
    }
}

/// The last failed attempt, kept as one small file in the app's own cache folder so the
/// stage can be read from the device when its unified log cannot be collected. Counts,
/// error codes and media format identifiers only: never a file name, path, URL or any
/// content. Each failure replaces the previous file.
private struct TrailerFailureDiagnostic: Encodable {
    struct Music: Encodable {
        var fileExtension = ""
        var formatID = ""
        var naturalTimeScale: Int32 = 0
        var rangeStartValue: Int64 = 0
        var rangeStartTimescale: Int32 = 0
        var rangeDurationValue: Int64 = 0
        var rangeDurationTimescale: Int32 = 0
        var policy = ""
        /// Pieces of the music actually inserted before the run stopped.
        var pieces = 0
        var ducked = 0
    }

    var date = Date()
    var appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    var appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    var system = ProcessInfo.processInfo.operatingSystemVersionString
    var mode = ""
    var stage = ""
    var errorChain = ""
    /// The system error behind one of this app's own messages, when there was one.
    var wrappedErrorChain: String?
    var sources = 0
    var skipped = 0
    var recovered = 0
    var segments = 0
    var tracks = 0
    var renderWidth = 0
    var renderHeight = 0
    var outputSeconds = 0.0
    var music: Music?

    func persist() throws {
        let folder = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("NasFinderTrailerDiagnostics", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appendingPathComponent("lastFailure.json"), options: .atomic)
    }
}

/// What the editor currently shows. Owned by `VideoTrailerView`, not the sheet, so it is
/// still exactly as the user left it after a failed attempt, after the music browser and
/// when the editor is opened again.
/// The prepared plan the settings panel shows, computed once for both the panel and the
/// suspended-draft length so the two can never drift apart.
/// 저장본에서 작업 폴더로 복사한 결과. 상대 경로를 복사된 파일 주소로 이어 준다.
struct TrailerRestoredFiles: Sendable {
    let folder: URL
    let copies: [String: URL]
    let failed: [String]
}

enum TrailerPreparedPlan {
    /// 직접 편집한 장면 목록을 그대로 계획으로 바꾼다. 제외한 장면과 사라진 소스의 장면은 빠지고,
    /// 시간 값은 실제 소스 길이 안으로 맞춘다. 자동 추천 규칙은 쓰지 않는다.
    /// 최소 길이는 UI 정책(0.2초)이 아니라 물리적 최소(프레임 한 장)라서, 예산이 피크 중심으로 좁힌 짧은 자동 장면이
    /// 미리보기·내보내기·저장 뒤 다시 열기에서 조용히 늘어나지 않고 목록의 길이 그대로 계획이 된다.
    static func manual(_ edits: [TrailerEditScene], sources: [VideoTrailerSource]) -> [VideoTrailerScene] {
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [VideoTrailerScene] = []
        for edit in edits where !edit.excluded {
            guard let source = byID[edit.sourceID] else { continue }
            var scene: VideoTrailerScene
            if edit.chosenMovieTime == true {
                let start = source.isImage ? 0 : min(max(0, edit.start), source.duration)
                let length = source.isImage ? edit.length : min(edit.length, source.duration - start)
                guard length.isFinite, length > 0 else { continue }
                scene = VideoTrailerScene(id: result.count, start: start, length: length)
            } else if source.isImage {
                let bounds = TrailerSceneEditor.planDurationBounds(scene: edit, source: source)
                scene = VideoTrailerScene(id: result.count, start: 0, length: min(bounds.maximum, max(bounds.minimum, edit.length)))
            } else {
                guard source.duration > 0 else { continue }
                let bounds = TrailerSceneEditor.planDurationBounds(scene: edit, source: source)
                let start = min(max(0, edit.start), max(0, source.duration - bounds.minimum))
                let length = min(bounds.maximum, max(bounds.minimum, edit.length))
                scene = VideoTrailerScene(id: result.count, start: start, length: length)
            }
            scene.sourceID = source.id
            scene.followsMovieTime = edit.chosenMovieTime == true
            scene.keepsInclusion = !edit.isPureAutomatic
            scene.muted = edit.muted && !source.isImage
            scene.fitsFrame = edit.fitsFrame
            scene.volume = source.isImage ? 1 : min(1, max(0, edit.volume))
            scene.offsetX = min(1, max(-1, edit.offsetX))
            scene.offsetY = min(1, max(-1, edit.offsetY))
            if let caption = edit.caption, !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scene.caption = caption
            }
            // 사진도 저장된 배속을 예산·시간표와 같은 뜻으로 따른다(원본 시간 길이 ÷ 배속 = 출력 길이). 저장 값은 바꾸지 않고, 범위 밖 값만 계획에서 1로 읽는다.
            if var adjustments = edit.adjustments {
                adjustments.rate = TrailerSceneEditor.outputRate(edit)
                scene.adjustments = adjustments.isNeutral ? nil : adjustments
            }
            result.append(scene)
        }
        return result
    }

    static func base(mode: VideoTrailerMode, sources: [VideoTrailerSource], total: Double?,
                     clipLength: Double, manual: [TrailerEditScene]? = nil) -> [VideoTrailerScene] {
        if let manual { return Self.manual(manual, sources: sources) }
        return mode == .mediaMusic ? VideoTrailerBatchPlan.wholeMedia(sources: sources)
            : VideoTrailerBatchPlan.selection(sources: sources, total: total, clipLength: clipLength)
    }

    /// Empty when the chosen music cannot be matched within the repeat limit.
    static func scenes(mode: VideoTrailerMode, sources: [VideoTrailerSource], total: Double,
                       clipLength: Double, music: TrailerMusicSelection?,
                       manual: [TrailerEditScene]? = nil,
                       cardsDuration: Double = 0.0) -> [VideoTrailerScene] {
        let base = base(mode: mode, sources: sources, total: total, clipLength: clipLength, manual: manual)
        guard let music, !base.contains(where: \.followsMovieTime) else { return base }
        switch music.policy {
        case .fitMusic:
            // 직접 편집한 흔적이 있으면 편집 목록이 곧 최종 계획이다. 두 번째 맞춤이 그 장면을 반복하거나 자르거나 다시 정하지 못하고,
            // 음악이 목록보다 짧거나 길어도 음악은 영상 끝에 맞춰 이어 재생되거나 멈춘다(렌더가 같은 규칙을 쓴다).
            let bodyTarget = music.fittedDuration - cardsDuration
            if TrailerSceneEditor.keepsManualScenesAsIs(manual) { return base }
            guard bodyTarget >= 0.5 else { return [] }
            return VideoTrailerBatchPlan.fitted(base, to: bodyTarget) ?? []
        case .loopMusic:
            guard music.duration > 0 else { return 0 <= TrailerMusic.maximumRepeats ? base : [] }
            let baseTotal = TrailerSceneEditor.outputBodyDuration(planned: base)
            let repeats = max(1, Int((baseTotal / music.duration - 0.000001).rounded(.up)))
            return repeats <= TrailerMusic.maximumRepeats ? base : []
        case .single:
            return base
        }
    }

    /// 지금 자동 계획을 직접 편집용 장면 목록으로 옮긴다. 계획에 들지 못한 소스도 목록에 남긴다:
    /// 사진은 포함으로, 영상은 제외로 표시해 어느 것도 조용히 사라지지 않는다.
    /// 음악 길이 맞춤의 총길이는 음악 예산이라 그대로 시드하면 뒤쪽 소스(마지막 샷)가 빠진다. 맞춤이면 전체 추천에서 시작하고
    /// 길이는 `fitScenesToMusic`이 보호 구간을 지키며 정한다.
    static func seedEdits(mode: VideoTrailerMode, sources: [VideoTrailerSource], total: Double,
                          clipLength: Double, music: TrailerMusicSelection?) -> [TrailerEditScene] {
        let seedTotal = music?.policy == .fitMusic
            ? VideoTrailerBatchPlan.recommendedTotal(sources: sources, clipLength: clipLength) : total
        return seedEdits(mode: mode, sources: sources, total: seedTotal, clipLength: clipLength)
    }

    static func seedEdits(mode: VideoTrailerMode, sources: [VideoTrailerSource], total: Double,
                          clipLength: Double) -> [TrailerEditScene] {
        if mode == .trailer {
            // Android withRegeneratedPlan과 같은 규칙: 모든 보호 동작에서 시작해 길이를 나누고, 그 동작보다 짧게는 줄이지 않는다.
            let seeded = VideoTrailerBatchPlan.actionSeed(sources: sources, total: total, clipLength: clipLength)
            if !seeded.isEmpty { return seeded }
        }
        let planned = base(mode: mode, sources: sources, total: total, clipLength: clipLength)
        var result: [TrailerEditScene] = []
        var next = 1
        let sourceByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func append(_ scene: VideoTrailerScene, excluded: Bool = false) {
            // 근거 있는 추천 창은 그대로 동작 보호 구간이 되어 이후 길이 조절·음악 맞춤에서 잘리지 않는다.
            let source = sourceByID[scene.sourceID]
            let protects = source.map { !$0.isImage && $0.plan.hasEvidence } ?? false
            let action = source?.plan.protectedInterval(start: scene.start, length: scene.length)
            result.append(TrailerEditScene(id: next, sourceID: scene.sourceID, start: scene.start,
                                           length: scene.length, excluded: excluded,
                                           actionStart: protects ? action?.start : nil,
                                           actionEnd: protects ? action?.end : nil))
            next += 1
        }
        for scene in planned { append(scene) }
        let covered = Set(planned.map(\.sourceID))
        for source in sources where !covered.contains(source.id) {
            if source.isImage {
                var scene = VideoTrailerScene(id: 0, start: 0, length: source.weightedImageLength(clipLength: clipLength))
                scene.sourceID = source.id
                append(scene)
            } else if source.duration > 0 {
                let length = VideoTrailerBatchPlan.sceneLength(source, clipLength: clipLength)
                var scene = source.plan.proposal(total: length, clipLength: length).first
                    ?? VideoTrailerScene(id: 0, start: 0, length: length)
                scene.sourceID = source.id
                append(scene, excluded: true)
            }
        }
        return result
    }
}

struct TrailerSettingsDraft {
    var sources: [VideoTrailerSource]
    var total: Double
    var clipLength: Double
    var aspectRatio: OutputAspectRatio?
    var music: TrailerMusicSelection?
    /// 장면 직접 편집 목록. nil이면 자동 추천 계획을 쓴다.
    var scenes: [TrailerEditScene]?
    var nextSceneID = 1
    /// 이 초안이 이미 알고 있는 소스. 여기 없는 새 소스만 목록 끝에 붙이므로 사용자가 뺀 것은 되살아나지 않는다.
    var knownIDs: Set<Int> = []
    /// Whether each "다른 길이" slider is open.
    var showingDuration = false
    var showingClipLength = false
    /// 일괄 적용 자막 스타일
    var batchCaption: TrailerCaption? = nil
    var introCard: TrailerTitleCard = TrailerTitleCard()
    var outroCard: TrailerTitleCard = TrailerTitleCard()
    /// 사용자가 정한 전체 길이(카드 포함, 넘지 않는 예산). nil이면 없음.
    var budgetTarget: Double? = nil
    /// 클립 길이 줄에서 마지막으로 숫자를 골랐는지(추천이면 false). 숫자면 예산은 컷을 다시 늘리지 않는다.
    var clipChoiceExplicit = false
    var projectSceneSeconds: Double? = nil
    /// 독립 음성 해설 1레인. 출력 시간 기준이며 영상 배속과 무관하다.
    var voiceovers: [TrailerVoiceoverTake] = []
    var textMark: MovieTextMark?
}

/// What a suspended editor leaves in `TrailerDraftStore` and takes back when it is
/// reopened: the session itself, so nothing is fetched, analysed or shuffled again.
private final class TrailerSuspendedSession {
    let model: VideoTrailerModel
    let draft: TrailerSettingsDraft?
    let showedSettings: Bool
    /// 닫을 때 고르고 있던 장면. 다시 열면 같은 장면이 선택된 채로 시작한다.
    let selectedSceneID: Int?

    init(model: VideoTrailerModel, draft: TrailerSettingsDraft?, showedSettings: Bool, selectedSceneID: Int? = nil) {
        self.model = model
        self.draft = draft
        self.showedSettings = showedSettings
        self.selectedSceneID = selectedSceneID
    }
}

/// One showing of the editor together with the draft it opens on, so the editor is never
/// on screen without the data it edits.
private struct TrailerSettingsPresentation: Identifiable {
    let id = UUID()
    let draft: TrailerSettingsDraft
}

/// A bounded-memory thumbnail decode off the main actor: never the full-resolution
/// original, which a plain `UIImage(contentsOfFile:)` on a large photo would block the
/// main actor decoding.
func trailerThumbnailImage(at url: URL, maxPixelSize: CGFloat) async -> UIImage? {
    await Task.detached(priority: .userInitiated) {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else { return nil }
        return UIImage(cgImage: cgImage)
    }.value
}

/// Nominal duration assigned to still images so the batch planner's duration-weighted
/// math has a sensible value; a photo scene itself always lasts its own randomized
/// fraction (35%-75%) of the video clip length, and this value never limits which
/// clip lengths can be chosen.
private let trailerImageNominalDuration = 4.0

/// 디스크에 저장된 프로젝트를 편집기가 이어받을 때 `TrailerDraftEntry.session`에 들어가는 값.
final class TrailerPersistedSession {
    let record: TrailerProjectRecord
    init(record: TrailerProjectRecord) { self.record = record }
}

enum TrailerNaming {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        return f
    }()

    static func baseTimestamp(date: Date = Date()) -> String {
        formatter.string(from: date)
    }

    static func defaultDraftTitle(mode: VideoTrailerMode, date: Date = Date(), generalMovie: Bool = false) -> String {
        let suffix = mode == .mediaMusic ? "뮤비" : generalMovie ? "영화" : "예고편"
        return "\(baseTimestamp(date: date))-\(suffix)"
    }

    static func outputFilename(mode: VideoTrailerMode, date: Date = Date(), generalMovie: Bool = false) -> String {
        "\(defaultDraftTitle(mode: mode, date: date, generalMovie: generalMovie)).mp4"
    }
}

enum TrailerEditorArea: String, CaseIterable, Identifiable {
    case edit = "편집"
    case make = "영상 만들기"
    var id: String { rawValue }
}

/// 완성 영상이 어느 편집 상태로 만들어졌는지. 지금 편집과 같을 때만 그 영상을 보여 주고 저장한다.
/// 렌더 시작 때 값으로 찍으므로, 렌더 중에 편집이 바뀌면 늦게 끝난 영상은 지금 결과가 되지 못한다.
struct TrailerOutputRevision: Equatable {
    var signature: TrailerDraftSignature
    var mode: VideoTrailerMode

    init(signature: TrailerDraftSignature, mode: VideoTrailerMode) {
        self.signature = signature
        self.signature.projectSceneSeconds = nil
        self.mode = mode
    }
}

/// 자막 확인을 기다리는 동작 하나.
private struct TrailerGuardedAction: Identifiable {
    let id = UUID()
    let run: () -> Void
}

extension Color {
    init(captionHex: String) {
        let hex = captionHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r, g, b: Double
        switch hex.count {
        case 6:
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        default:
            r = 1.0; g = 1.0; b = 1.0
        }
        self.init(red: r, green: g, blue: b)
    }
}

/// 장면 자막. 미리보기 화면 높이에 비례해 그리며, 내보내기(`captionAnimationTool`)도 같은 기준값으로 그린다.
struct CaptionOverlayView: View {
    let caption: TrailerCaption

    var body: some View {
        GeometryReader { geometry in
            if let image = TrailerCaptionRenderer.renderImage(
                text: caption.text,
                fontName: caption.fontName,
                captionSize: caption.captionSize,
                textColorHex: caption.colorHex,
                hasShadow: caption.hasShadow,
                shadowColorHex: caption.shadowColorHex,
                shadowOpacity: caption.shadowOpacity,
                lineSpacing: caption.lineSpacing,
                column: caption.column,
                row: caption.row,
                renderSize: geometry.size
            ) {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 저장 변경 감지용 서명. 이 값이 바뀌면 잠시 뒤 프로젝트를 자동 저장한다.
private struct TrailerProjectChangeKey: Equatable {
    var draft: TrailerDraftSignature?
    var mode: VideoTrailerMode
    var output: String?
    var sourceCount: Int
    var itemCount: Int
    var staged: Bool
    var selectedScene: Int?
}

struct VideoTrailerView: View {
    /// Grows when the user adds material from the Finder panel; a source's id is its index here.
    @State private var items: [RemoteFileItem]
    /// Routes each item to the service it came from (NAS, PhoneHard, Photos, system files).
    @State private var routed: TrailerRoutedService
    /// The mode this editor is in right now: it starts as the caller's (or the saved draft's)
    /// and the top selector of the editor changes it without leaving the editor.
    @State private var mode: VideoTrailerMode
    /// The mode the video currently shown was made in, for the name it is saved under.
    @State private var outputMode: VideoTrailerMode?
    @Environment(\.dismiss) private var systemDismiss
    @Environment(\.trailerEditorClose) private var hostedClose
    @EnvironmentObject private var inboxStore: SharedInboxStore
    @EnvironmentObject private var connectionStore: ConnectionStore
    @StateObject private var model: VideoTrailerModel
    @StateObject private var history = TrailerEditHistory()
    @ObservedObject private var projects = TrailerProjectStore.shared
    @State private var presentedSettings: TrailerSettingsPresentation?
    @State private var draft: TrailerSettingsDraft?
    /// This editing session in `TrailerDraftStore`, the same before and after a suspension.
    /// It is also the id of the project saved on disk.
    @State private var savedLocation: SharedInboxRecord?
    @State private var sessionID: UUID
    @State private var didBegin = false
    /// The user already chose how this showing ends, so `onDisappear` leaves it alone.
    @State private var exitHandled = false
    @State private var showingStalePrompt = false
    @State private var resumeNotice: String?
    @State private var selectedSceneID: Int?
    @State private var saveTask: Task<Void, Never>?
    @State private var finderRequest = 0
    @State private var finderCloseRequest = 0
    @State private var showingAppSettings = false
    @State private var pendingStage = false
    @State private var addNotice: String?
    @State private var persistedRecord: TrailerProjectRecord?
    /// 아직 저장 기록이 없는 새 편집본의 기본 이름 기준 시각.
    @State private var sessionStartedAt = Date()
    /// 자막 탭의 입력 초안. 적용/입력 취소를 고르기 전에는 장면에 들어가지도 버려지지도 않는다.
    @StateObject private var captionDraft = TrailerCaptionDraft()
    @State private var guardedAction: TrailerGuardedAction?
    /// 마지막으로 디스크 저장이 확인된 편집 상태. 지금 상태와 같을 때만 "저장됨"이다.
    @State private var savedChangeKey: TrailerProjectChangeKey?
    /// 닫기 전 저장이 실패했다. 저장되지 않은 채 조용히 닫지 않는다.
    @State private var isPreparingExport = false
    @State private var exitSaveFailed = false
    @State private var exitTab: AppTab?
    /// 이 편집의 비공개 오염 플래그. 프라이버시 모드에서 시작했거나 입력 중 하나라도 비공개 출처이면 켜지고,
    /// 편집본·출력(폰하드 파일)·컬렉션 영상으로 이어진다. 한 번 켜지면 자동으로 풀리지 않는다.
    @State private var originTaint: Bool
    private let moviePreset: MoviePreset?
    private let keepsSelectionOrder: Bool
    private let isResumed: Bool
    private let reopensSettings: Bool
    private var showingSettings: Bool { presentedSettings != nil }
    private var service: any RemoteFileService { routed }

    /// With `resuming` the editor continues that suspended session instead of starting one.
    init(items: [RemoteFileItem], service: any RemoteFileService, mode: VideoTrailerMode = .trailer,
         keepsSelectionOrder: Bool = false, resuming entry: TrailerDraftEntry? = nil, originPrivate: Bool = false, moviePreset: MoviePreset? = nil, generalMovie: Bool = false) {
        self.moviePreset = entry == nil ? moviePreset : nil
        self.keepsSelectionOrder = keepsSelectionOrder
        _originTaint = State(initialValue: PrivacyMode.capturedOrigin(inputPrivate: originPrivate
            || entry?.isPrivate == true
            || items.contains { PrivacyMode.isPrivateOrigin(connectionID: $0.connectionID, path: $0.path) }))
        let suspended = entry?.session as? TrailerSuspendedSession
        let persisted = entry?.session as? TrailerPersistedSession
        isResumed = suspended != nil || persisted != nil
        reopensSettings = suspended?.showedSettings ?? persisted?.record.showedSettings ?? false
        _items = State(initialValue: items)
        _routed = State(initialValue: (service as? TrailerRoutedService) ?? TrailerRoutedService(fallback: service))
        _mode = State(initialValue: persisted.map { $0.record.mode == "mediaMusic" ? .mediaMusic : .trailer } ?? mode)
        _model = StateObject(wrappedValue: suspended?.model ?? VideoTrailerModel(generalMovie: persisted?.record.generalMovie ?? (entry == nil && generalMovie)))
        _draft = State(initialValue: suspended?.draft)
        _selectedSceneID = State(initialValue: suspended?.selectedSceneID)
        _sessionID = State(initialValue: entry?.id ?? UUID())
        _persistedRecord = State(initialValue: persisted?.record)
    }

    @AppStorage(AppThemePreference.storageKey) private var themeRawValue = AppThemePreference.light.rawValue

    var body: some View {
        let _ = themeRawValue
        workspace
            .environment(\.moviePrivateOwner, originTaint)
            .modifier(PreserveMediaNavigation())
            .task { await begin() }
            // Autosave: a short pause after the last real change, with the result shown in the header.
            .onChange(of: changeKey) { _, _ in scheduleSave() }
            .onChange(of: draft?.signature) { _, _ in if let draft { history.observe(draft) } }
            .onChange(of: model.sources.map(\.id)) { _, _ in absorbStagedSources() }
            .onChange(of: model.isBusy) { _, busy in
                if !busy, pendingStage { stageAdded() }
                if !busy { seedScenesIfNeeded() }
            }
            // 자동 추천으로 되돌리면 그 자동 계획이 다시 장면 목록이 된다.
            .onChange(of: draft.map { $0.scenes == nil }) { _, automatic in
                if automatic == true { seedScenesIfNeeded() }
            }
            .alert("영상 편집 알림", isPresented: Binding(get: { addNotice != nil }, set: { if !$0 { addNotice = nil } })) {
                Button("확인", role: .cancel) { addNotice = nil }
            } message: { Text(addNotice ?? "") }
            // 적용하지 않은 자막 입력은 장면·탭·영역 전환, 저장, 만들기, 닫기 전에 반드시 묻는다.
            .alert("자막 변경을 적용할까요?", isPresented: Binding(
                get: { guardedAction != nil }, set: { if !$0 { guardedAction = nil } }),
                presenting: guardedAction) { pending in
                Button("적용") {
                    applyPendingCaption()
                    guardedAction = nil
                    pending.run()
                }
                Button("입력 취소", role: .destructive) {
                    captionDraft.discard(scenes: draft?.scenes)
                    guardedAction = nil
                    pending.run()
                }
                Button("계속 편집", role: .cancel) { guardedAction = nil }
            } message: { _ in
                Text("적용하지 않은 자막 입력이 있습니다.")
            }
            .alert("편집본을 저장하지 못했습니다", isPresented: $exitSaveFailed) {
                Button("다시 저장") { closeAfterSaving(thenOpen: exitTab) }
                Button("저장하지 않고 닫기", role: .destructive) {
                    let tab = exitTab
                    exitTab = nil
                    requestExit()
                    if let tab { AppShellRouter.shared.request = tab }
                }
                Button("계속 편집", role: .cancel) { exitTab = nil }
            } message: {
                Text(projects.state(sessionID).label)
            }
            #if targetEnvironment(macCatalyst)
            .fullScreenCover(item: $savedLocation) { record in
                SavedMovieFolderSheet(recordID: record.id).environmentObject(inboxStore)
            }
            #else
            .sheet(item: $savedLocation) { record in
                SavedMovieFolderSheet(recordID: record.id).environmentObject(inboxStore)
            }
            #endif
            .sheet(isPresented: $showingAppSettings) {
                NavigationStack {
                    AppSettingsView(connectionCount: connectionStore.connections.count)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { showingAppSettings = false } } }
                }
            }
    }

    private var projectTitle: String {
        // 사용자가 정한 이름이 먼저이고, 없으면 만든 시각 기준 기본 이름(yyMMdd-HHmmss-예고편/뮤비)이다.
        projects.records[sessionID]?.customTitle ?? persistedRecord?.customTitle
            ?? TrailerNaming.defaultDraftTitle(
                mode: mode, date: projects.records[sessionID]?.createdAt ?? persistedRecord?.createdAt ?? sessionStartedAt, generalMovie: model.generalMovie)
    }

    private var changeKey: TrailerProjectChangeKey {
        TrailerProjectChangeKey(draft: draft?.signature, mode: mode, output: model.outputURL?.lastPathComponent,
                                sourceCount: model.sources.count, itemCount: items.count, staged: model.isStaged,
                                selectedScene: selectedSceneID)
    }

    private var sink: TrailerProjectSink {
        TrailerProjectSink(add: { added, origin in addItems(added, origin) })
    }

    private var draftBinding: Binding<TrailerSettingsDraft> {
        Binding(get: { draft ?? currentDraft() }, set: { draft = $0 })
    }

    private func chrome(for tier: TrailerWorkspaceTier) -> TrailerEditorChrome {
        let state = projects.state(sessionID)
        var chrome = TrailerEditorChrome()
        chrome.title = projectTitle
        // 파인더는 모든 폭에서 닫힌 채 시작하므로 재료 추가는 늘 보인다(Mac 셸 안에서는 유일한 여는 길).
        chrome.showsAdd = true
        chrome.onAdd = { finderRequest += 1 }
        chrome.canUndo = history.canUndo
        chrome.canRedo = history.canRedo
        chrome.onUndo = undo
        chrome.onRedo = redo
        chrome.saveLabel = state.label
        switch state {
        case .failed: chrome.saveFailed = true
        case .saving: chrome.isSavingDraft = true
        case .saved: chrome.isDraftSaved = savedChangeKey == changeKey
        case .idle: break
        }
        chrome.onRetrySave = { scheduleSave(immediately: true) }
        chrome.onSaveDraft = { runGuarded { _ = Task { @MainActor in await saveDraftNow() } } }
        chrome.onOpenSavedLocation = {
            inboxStore.reload()
            guard inboxStore.errorMessage == nil, let saved = model.savedRecordID, let record = inboxStore.records.first(where: { $0.id == saved }) else {
                addNotice = "현재 폰하드에서 이 저장본을 찾을 수 없습니다."
                return
            }
            savedLocation = record
        }
        chrome.onSaveAndExport = {
            runGuarded {
                if isOutputCurrent {
                    model.save(to: inboxStore, revision: currentRevision, isPrivate: originTaint)
                } else {
                    apply(currentDraft(), saveToInbox: true)
                }
            }
        }
        chrome.onCancelWork = { model.cancelCurrentWork() }
        chrome.onRetryRender = { runGuarded(retry) }
        chrome.projectID = sessionID
        chrome.guarded = { runGuarded($0) }
        chrome.voiceURL = { [model] in model.voiceFiles[$0] }
        chrome.stageVoiceover = { [model] url, id in try model.stageVoiceover(copying: url, id: id) }
        chrome.voiceWorkFolder = { [model] in model.workDirectory }
        chrome.saveDraftNow = { await saveDraftNow() }
        return chrome
    }

    /// 지금 화면의 편집 상태. 완성 영상이 이것으로 만들어졌을 때만 지금 결과다.
    private var currentRevision: TrailerOutputRevision {
        TrailerOutputRevision(signature: currentDraft().signature, mode: mode)
    }

    private var isOutputCurrent: Bool {
        model.outputURL != nil && model.outputRevision == currentRevision
    }

    /// 적용하지 않은 자막 입력이 있으면 먼저 적용/입력 취소를 묻고, 고른 다음에 동작을 잇는다.
    private func runGuarded(_ action: @escaping () -> Void) {
        guard captionDraft.isDirty else { action(); return }
        guardedAction = TrailerGuardedAction(run: action)
    }

    private func applyPendingCaption() {
        guard var current = draft else { captionDraft.isDirty = false; return }
        captionDraft.apply(to: &current.scenes)
        draft = current
    }

    /// 지금 편집본을 디스크에 저장하고 끝날 때까지 기다린다. 렌더와 무관하며, 성공해야 "저장됨"이다.
    @discardableResult
    private func saveDraftNow() async -> Bool {
        // 아직 소스를 받는 중이면 저장할 편집본이 없다. 열린 세션은 그대로 남는다.
        guard model.isStaged, !model.sources.isEmpty || draft != nil, didBegin else { return true }
        saveTask?.cancel()
        let key = changeKey
        let saved = await projects.saveNow(makeSnapshot())
        if saved { savedChangeKey = key }
        return saved
    }

    /// 닫기·나가기는 편집본 저장이 확인된 뒤에만 한다. 실패하면 닫지 않고 다시 저장할지 묻는다.
    private func closeAfterSaving(thenOpen tab: AppTab? = nil) {
        exitTab = tab
        guard model.hasResumableWork else {
            exitTab = nil
            requestExit()
            if let tab { AppShellRouter.shared.request = tab }
            return
        }
        Task { @MainActor in
            guard await saveDraftNow() else {
                exitSaveFailed = true
                return
            }
            exitTab = nil
            requestExit()
            if let tab { AppShellRouter.shared.request = tab }
        }
    }

    private func undo() {
        let current = draft ?? currentDraft()
        guard let previous = history.undo(current: current) else { return }
        draft = previous
    }

    private func redo() {
        let current = draft ?? currentDraft()
        guard let next = history.redo(current: current) else { return }
        draft = next
    }

    /// 전체 화면 커버면 시스템 dismiss, Mac 셸 내용 영역에 올린 편집기면 그 편집기를 내리는 동작.
    private func dismiss() {
        if let hostedClose { hostedClose.run() } else { systemDismiss() }
    }

    private func leave(to tab: AppTab?) {
        runGuarded { closeAfterSaving(thenOpen: tab) }
    }

    private var workspace: some View {
        TrailerWorkspace(
            finderOpenRequest: finderRequest,
            finderCloseRequest: finderCloseRequest,
            editor: { tier in mediaContent(tier: tier) },
            finder: { isOverlay, close in
                TrailerFinderPanel(sink: sink, projectName: projectTitle, isOverlay: isOverlay, close: close)
            },
            openSettings: { showingAppSettings = true },
            leave: leave(to:))
    }

    private func mediaContent(tier: TrailerWorkspaceTier) -> some View {
        NavigationStack {
            TrailerSettingsHost(
                mode: mode,
                draft: $draft,
                opening: currentDraft(),
                skippedCount: model.skippedCount,
                recoveredCount: model.recoveredCount,
                isBusy: model.isBusy || isPreparingExport,
                legacyAnalysisPending: model.isRefreshingLegacyAnalysis,
                status: model.status,
                exportProgress: model.exportProgress,
                joinProgress: model.joinProgress,
                outputURL: model.outputURL,
                error: model.error,
                onModeChange: changeMode,
                onClose: { runGuarded { closeAfterSaving() } },
                onDiscard: discardAndDismiss,
                onSave: {
                    // 지금 편집 상태로 만든 영상만, 폰하드가 실제로 받은 뒤에 저장됨이 된다.
                    runGuarded {
                        guard isOutputCurrent else { return }
                        model.save(to: inboxStore, revision: currentRevision, isPrivate: originTaint)
                    }
                },
                isSaved: model.isSaved,
                apply: { _ in runGuarded { apply(currentDraft()) } },
                selectedSceneID: $selectedSceneID,
                chrome: chrome(for: tier),
                captionDraft: captionDraft,
                isOutputCurrent: isOutputCurrent,
                renderPlan: model.isBusy ? model.renderPlan : [],
                outputName: model.outputName ?? TrailerNaming.outputFilename(mode: outputMode ?? mode, generalMovie: model.generalMovie),
                savedFilename: model.isSaved ? model.savedFilename : nil
            )
            .background(PorcelainMetrics.paper)
            // Both modes go straight to the editor once the sources are in, before any
            // clip is joined, any photo scene is encoded or anything is exported.
            .onChange(of: model.isAwaitingSettings) {
                _, awaiting in
                if awaiting { openSettings() }
            }
            .onChange(of: model.isBusy, initial: true) { _, _ in
                watchVideoHomeProgress()
            }
            .onChange(of: model.error) { _, _ in
                watchVideoHomeProgress()
            }
            // SwiftUI reports this both when the app's return to the dashboard takes the
            // editor down without either close button and while a full-screen presentation
            // (the music browser) merely covers it. Either way the session is only kept:
            // nothing is cancelled or removed, and `begin` takes it back on reappearing.
            .onDisappear {
                guard !exitHandled, model.hasResumableWork else { return }
                suspendSession()
            }
            .alert("편집본 파일이 사라졌습니다", isPresented: $showingStalePrompt) {
                Button("다시 가져오기") {
                    resumeNotice = nil
                    model.restage(items: items, service: service, mode: mode)
                }
                Button("이 편집 버리기", role: .destructive) { discardAndDismiss() }
                Button("닫기", role: .cancel) { suspendAndDismiss() }
            } message: {
                Text(["이 편집을 위해 받아 둔 사진·영상이 기기에서 지워졌습니다. 순서와 설정은 그대로 두고 원본에서 다시 가져올 수 있습니다.",
                      resumeNotice].compactMap { $0 }.joined(separator: " "))
            }
            .alert("편집본을 다시 열었습니다", isPresented: Binding(
                get: { resumeNotice != nil && !showingStalePrompt },
                set: { if !$0 { resumeNotice = nil } })) {
                Button("확인", role: .cancel) { continueResume() }
            } message: {
                Text(resumeNotice ?? "")
            }
        }
    }

    // MARK: 소스 추가

    /// Material chosen in the Finder panel joins this project. Items already in it are skipped;
    /// nothing already staged is touched, and a render that is running finishes first.
    private func addItems(_ added: [RemoteFileItem], _ origin: any RemoteFileService) {
        let known = Set(items.map(\.id))
        let fresh = added.filter { $0.isTrailerEligible && !known.contains($0.id) }
        guard !fresh.isEmpty else {
            addNotice = "이미 이 프로젝트에 있거나 영상·사진이 아닌 항목이라 추가하지 않았습니다."
            return
        }
        routed.register(fresh, service: origin)
        if fresh.contains(where: { PrivacyMode.isPrivateOrigin(connectionID: $0.connectionID, path: $0.path) }) {
            originTaint = true
        }
        items.append(contentsOf: fresh)
        finderCloseRequest += 1
        addNotice = "\(fresh.count)개를 현재 프로젝트에 추가합니다." + (fresh.count < added.count ? " 중복·미지원 \(added.count - fresh.count)개는 건너뛰었습니다." : "")
        stageAdded()
    }

    private func stageAdded() {
        guard !model.isBusy else { pendingStage = true; return }
        pendingStage = false
        model.start(items: items, service: routed, mode: mode, keepsInputOrder: true)
    }

    /// Newly staged sources are appended to the end of the user's order; ones the user took out stay out.
    private func absorbStagedSources() {
        guard var current = draft, didBegin else { return }
        if current.absorbNewSources(model.sources) { draft = current }
    }

    /// A new editor stages its sources; a reopened one checks what is really still there
    /// and continues from it, saying so plainly when something is gone.
    private func begin() async {
        TrailerDraftStore.shared.reopen(sessionID)
        // A render cancelled on the way out may still be unwinding.
        while model.isSuspending, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        guard !Task.isCancelled, !didBegin else { return }
        didBegin = true
        // A project saved on disk is brought into this model's own working folder first; the
        // saved copies are only read, so nothing the editor does later can remove them.
        if let record = persistedRecord, model.sources.isEmpty {
            guard let files = await model.copyStoredFiles(record: record, store: projects) else {
                // 복사 중 닫혔다. 저장된 프로젝트는 건드리지 않았고 다음에 열 때 처음부터 다시 불러온다.
                didBegin = false
                return
            }
            let restored = model.adopt(record: record, restored: files)
            draft = restored
            selectedSceneID = record.selectedSceneID
            keepValidSceneSelection()
            history.reset(to: restored)
            // 편집본에는 그 편집 상태로 만든 영상만 저장된다. 같은 상태로 되살렸으니 지금 결과다.
            model.markRestoredOutput(currentRevision)
            savedChangeKey = changeKey
            refreshLegacyAnalysis()
            let unreadable = projects.missing(record)
            if !unreadable.isEmpty {
                resumeNotice = "저장된 파일 \(unreadable.count)개를 찾을 수 없습니다. 있는 것은 그대로 불러왔습니다."
            }
            if !files.failed.isEmpty {
                resumeNotice = (resumeNotice.map { $0 + " " } ?? "")
                    + "복사하지 못한 파일 \(files.failed.count)개: " + files.failed.joined(separator: ", ")
            }
        } else if draft != nil {
            keepValidSceneSelection()
            history.reset(to: draft)
        }
        guard isResumed else {
            if model.sources.isEmpty { model.start(items: items, service: service, mode: mode, keepsInputOrder: keepsSelectionOrder) }
            return
        }
        // Work that was never cancelled is still running and shows its own progress.
        guard !model.isBusy else { return }
        let lost = model.reconcile()
        var notes: [String] = []
        if lost.output { notes.append("완성했던 영상 파일이 사라져 다시 만들어야 합니다.") }
        if let music = draft?.music, !model.holdsMusic(music) {
            draft?.music = nil
            notes.append("골라 둔 음악 파일을 찾을 수 없어 음악 선택을 비웠습니다.")
        }
        resumeNotice = notes.isEmpty ? nil : notes.joined(separator: " ")
        if lost.sources {
            showingStalePrompt = true
        } else if notes.isEmpty {
            continueResume()
        }
    }

    /// 구버전으로 저장된 영상의 분석에는 타격 검증 정보가 없다. 열린 뒤 백그라운드에서 다시 분석하되 결과는 메모리의 소스 분석에만
    /// 반영한다. 저장된 편집 상태(총길이·클립 길이·장면)는 열었다는 이유만으로 바꾸거나 다시 저장하지 않으며, 추천 재계산은
    /// 사용자가 명시적으로 초기화하거나 '추천으로 다시 맞춘 사본'을 만들 때만 일어난다.
    private func refreshLegacyAnalysis() {
        guard mode == .trailer else { return }
        let project = sessionID
        model.refreshLegacyAnalysis(
            accept: { !exitHandled && sessionID == project && !model.isBusy },
            applied: {})
    }

    private func continueResume() {
        if !model.isStaged {
            // Left while the sources were still coming in: only the missing ones are fetched.
            model.start(items: items, service: service, mode: mode, keepsInputOrder: isResumed || keepsSelectionOrder, draftSources: draft?.sources)
        } else if reopensSettings || model.outputURL == nil {
            openSettings()
        } else {
            seedScenesIfNeeded()
        }
    }

    /// Closing or cancelling suspends the editor; it never resets it. Only a showing with
    /// nothing staged yet ends the old way, and an earlier suspended editor of the same
    /// kind is never replaced without the user saying so.
    private func requestExit() {
        guard model.hasResumableWork else {
            exitHandled = true
            model.stop()
            dismiss()
            return
        }
        // Projects are independent and uncapped, so leaving never replaces another one.
        suspendAndDismiss()
    }

    private func watchVideoHomeProgress() {
        let key = "video." + sessionID.uuidString
        if !model.isBusy && model.error == nil {
            HomeTaskProgress.shared.remove(key)
        } else {
            HomeTaskProgress.shared.watch(
                id: key,
                changes: model.objectWillChange.eraseToAnyPublisher(),
                snapshot: { [weak model] in
                    guard let model else {
                        return nil
                    }
                    if model.isBusy || model.error != nil {
                        let detail = model.error ?? model.status
                        return HomeTaskProgress.Snapshot(
                            title: "영상 저장·내보내기",
                            detail: detail,
                            progress: model.exportProgress,
                            isPrivate: originTaint
                        )
                    }
                    return nil
                },
                open: {
                    AppShellRouter.shared.resumeDraftRequest = sessionID
                    AppShellRouter.shared.videoDestination = .drafts
                    AppShellRouter.shared.request = .video
                }
            )
        }
    }

    private func suspendSession() {
        let session = model
        session.pinMusic(draft?.music)
        var entry = TrailerDraftEntry(id: sessionID, mode: mode, items: items, service: service,
            session: TrailerSuspendedSession(model: session, draft: draft, showedSettings: showingSettings,
                                             selectedSceneID: selectedSceneID),
            discard: { session.stop() })
        // This run's own staged copy only, so the management screen's thumbnail never
        // reaches the original remote file; a finished video's own first frame stands
        // in for it once no staged source is left to draw from.
        entry.thumbnailURL = model.sources.first?.url ?? model.outputURL
        entry.thumbnailIsImage = model.sources.first?.isImage ?? false
        // The length the settings panel itself shows for the current prepared settings
        // (same plan computation, music fit/repeat policy included), with or without an
        // output file; a computed zero is shown as zero. Only with no prepared sources
        // does the nominal source sum stand in as an estimate.
        let prepared = currentDraft()
        let cardsDur = (prepared.introCard.isEnabled ? prepared.introCard.duration : 0.0)
            + (prepared.outroCard.isEnabled ? prepared.outroCard.duration : 0.0)
        if prepared.sources.isEmpty {
            entry.totalDuration = model.sources.reduce(0) { $0 + $1.duration } + cardsDur
        } else {
            let sceneList = TrailerPreparedPlan.scenes(
                mode: mode, sources: prepared.sources, total: prepared.total,
                clipLength: prepared.clipLength, music: prepared.music, manual: prepared.scenes,
                cardsDuration: cardsDur)
            let outroDur = prepared.outroCard.isEnabled ? prepared.outroCard.duration : 0.0
            let sceneDur = TrailerSceneEditor.outputBodyDuration(planned: sceneList, outroLength: outroDur)
            entry.totalDuration = sceneDur > 0 ? sceneDur + cardsDur : 0
        }
        entry.suspendedAt = Date()
        entry.customTitle = projects.records[sessionID]?.customTitle
        entry.generalMovie = model.generalMovie
        entry.isPrivate = originTaint ? true : nil
        TrailerDraftStore.shared.suspend(entry)
        // Leaving always saves what is on screen, without waiting for the autosave pause.
        scheduleSave(immediately: true)
    }

    // MARK: 자동 저장

    /// Saves the project a short moment after the last change. The staged copies are copied into
    /// the project's own folder and the metadata is replaced atomically; a failure keeps the earlier
    /// saved project untouched and is shown with a retry.
    private func scheduleSave(immediately: Bool = false) {
        guard model.isStaged, !model.sources.isEmpty || draft != nil, didBegin else { return }
        saveTask?.cancel()
        let snapshot = makeSnapshot()
        let key = changeKey
        saveTask = Task { @MainActor in
            if !immediately { try? await Task.sleep(for: .seconds(1.2)) }
            guard !Task.isCancelled else { return }
            if await projects.save(snapshot) { savedChangeKey = key }
        }
    }

    private func makeSnapshot() -> TrailerProjectSnapshot {
        model.projectSnapshot(id: sessionID, existing: projects.records[sessionID] ?? persistedRecord, mode: mode,
                              outputMode: outputMode, draft: currentDraft(), itemCount: items.count,
                              selectedSceneID: selectedSceneID, showedSettings: showingSettings,
                              isPrivate: originTaint, outputIsCurrent: isOutputCurrent,
                              // 새 편집본의 만든 시각은 머리글 기본 이름과 같은 시작 시각이다.
                              createdAt: sessionStartedAt)
    }

    private func suspendAndDismiss() {
        exitHandled = true
        // A render still running is cancelled; the staged sources and settings stay.
        model.suspend()
        suspendSession()
        dismiss()
    }

    private func discardAndDismiss() {
        exitHandled = true
        presentedSettings = nil
        saveTask?.cancel()
        TrailerDraftStore.shared.reopen(sessionID)
        model.stop()
        // The user confirmed discarding this edit: only this project's own folder goes.
        // Material basket items, collection videos and the originals are other files.
        projects.delete(sessionID)
        dismiss()
    }

    /// The draft brought in line with what is actually staged: the user's order and the
    /// current staged copies, minus sources that were excluded since (a decode failure).
    /// A thumbnail the user removed stays removed: this never appends a staged source the
    /// draft does not already hold. With no draft yet it is the automatic recommendation
    /// over every staged source, with no music.
    private func currentDraft() -> TrailerSettingsDraft {
        let staged = model.sources
        guard var draft else {
            let clipLength = model.recommendedClipLength
            // The length the recommendation really comes to, as the editor's starting total.
            let total = mode == .mediaMusic ? 0 : VideoTrailerBatchPlan.recommendedTotal(sources: staged, clipLength: clipLength)
            var fresh = TrailerSettingsDraft(sources: staged, total: total, clipLength: clipLength,
                                             aspectRatio: model.aspectRatio, music: model.music)
            fresh.knownIDs = Set(staged.map(\.id))
            return fresh
        }
        draft.sources = TrailerSceneEditor.reconcileSources(draftSources: draft.sources, stagedSources: staged)
        return draft
    }

    private func openSettings() {
        guard !model.sources.isEmpty else { return }
        let opening = currentDraft()
        draft = opening
        if presentedSettings == nil { presentedSettings = TrailerSettingsPresentation(draft: opening) }
        seedScenesIfNeeded()
    }

    /// 소스 준비가 끝난 지금의 자동 계획을 편집할 장면 목록으로 옮긴다. 새 준비는 예고편 사진 길이
    /// 측정까지 `isBusy` 동안 끝내고, 되살린 옛 편집본은 저장된 길이 그대로의 계획을 옮긴다.
    /// 장면 목록이 이미 있으면 길이·순서·자막·제외를 하나도 건드리지 않는다. 옮긴 목록이 자동 계획과
    /// 똑같은 영상을 만들 때만 지금 완성 영상을 계속 지금 결과로 둔다.
    private func seedScenesIfNeeded() {
        guard didBegin, model.isStaged, !model.isBusy, !showingStalePrompt else { return }
        var current = currentDraft()
        guard current.scenes == nil, !current.sources.isEmpty else { return }
        let before = TrailerOutputRevision(signature: current.signature, mode: mode)
        let automatic = TrailerPreparedPlan.scenes(mode: mode, sources: current.sources, total: current.total,
                                                   clipLength: current.clipLength, music: current.music)
        if let moviePreset { moviePreset.apply(to: &current) } else { current.beginSceneEditing(mode: mode) }
        // 음악 길이 맞춤이면 전체 추천에서 옮긴 장면을 보호 구간을 지키며 음악에 맞춘다(필요하면 반복 횟수를 올린다).
        if mode == .trailer, var selection = current.music, selection.policy == .fitMusic, selection.duration > 0,
           var edited = current.scenes {
            let cards = (current.introCard.isEnabled ? current.introCard.duration : 0)
                + (current.outroCard.isEnabled ? current.outroCard.duration : 0)
            let fit = TrailerSceneEditor.fitScenesToMusic(scenes: &edited, sources: current.sources, musicDuration: selection.duration,
                                                          startCount: selection.fitCount, cardsDuration: cards,
                                                          maximumRepeats: TrailerMusic.maximumRepeats,
                                                          outroLength: current.outroCard.isEnabled ? current.outroCard.duration : 0)
            current.scenes = edited
            selection.fitCount = fit.count
            current.music = selection
            // 보호한 장면이 음악보다 길면 그 실제 길이가 전체 길이다(달성할 수 없는 짧은 목표를 남기지 않는다).
            current.total = TrailerSceneEditor.effectiveFitDuration(fitted: selection.fittedDuration, scenes: edited, cardsDuration: cards,
                                                                    outroLength: current.outroCard.isEnabled ? current.outroCard.duration : 0)
        }
        let seeded = TrailerPreparedPlan.scenes(mode: mode, sources: current.sources, total: current.total,
                                                clipLength: current.clipLength, music: current.music, manual: current.scenes)
        let startsHistory = !history.canUndo
        draft = current
        if moviePreset == nil && Self.samePlan(automatic, seeded) {
            model.carryOutputRevision(from: before, to: TrailerOutputRevision(signature: current.signature, mode: mode))
        }
        // 처음 옮긴 목록은 되돌리기 단계가 아니다. 되돌리기 직후 다시 옮긴 것은 그 되돌리기와 한 단계로 묶인다.
        if startsHistory { history.reset(to: current) }
        keepValidSceneSelection()
    }

    private static func samePlan(_ lhs: [VideoTrailerScene], _ rhs: [VideoTrailerScene]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { a, b in
            a.sourceID == b.sourceID && abs(a.start - b.start) < 0.0005 && abs(a.length - b.length) < 0.0005
                && a.muted == b.muted && a.fitsFrame == b.fitsFrame && a.volume == b.volume
                && a.offsetX == b.offsetX && a.offsetY == b.offsetY && a.caption == b.caption
        }
    }

    /// 고른 장면이 없거나 목록에 없으면(예전 편집본·지운 장면) 첫 장면을 고른다.
    private func keepValidSceneSelection() {
        guard let scenes = draft?.scenes, let first = scenes.first else { return }
        if let id = selectedSceneID, scenes.contains(where: { $0.id == id }) { return }
        selectedSceneID = first.id
    }

    /// Makes the video from the draft exactly as it stands. The draft is kept whatever
    /// the outcome, so a failure never costs the user their order, lengths or music.
    private func apply(_ draft: TrailerSettingsDraft, saveToInbox: Bool = false) {
        guard !draft.sources.isEmpty, !model.isBusy, !isPreparingExport else { return }
        isPreparingExport = true
        presentedSettings = nil
        outputMode = mode
        self.draft = draft
        // Sources the user took out leave the session for good, so earlier undo steps that
        // still point at them are dropped.
        let dropsSources = model.sources.contains { staged in !draft.sources.contains { $0.id == staged.id } }
        let reconciled = TrailerSceneEditor.reconcileSources(draftSources: draft.sources, stagedSources: model.sources)
        // The edit state this render is made from, taken now: a later edit makes its result stale.
        var snapshot = draft
        snapshot.sources = reconciled
        let revision = TrailerOutputRevision(signature: snapshot.signature, mode: mode)
        // Value copies of everything the render reads (scenes with their captions, options,
        // music): later edits never change a running render.
        Task { @MainActor in
            defer { isPreparingExport = false }
            guard await saveDraftNow(), !exitHandled, revision == currentRevision else { return }
            model.start(items: items, service: service, mode: mode, generate: true, sourceOrder: reconciled.map(\.id),
                        total: draft.total, clipLength: draft.clipLength, aspectRatio: draft.aspectRatio, music: draft.music,
                        manualScenes: draft.scenes, draftSources: reconciled, revision: revision,
                        introCard: draft.introCard, outroCard: draft.outroCard,
                        voiceovers: draft.voiceovers, textMark: draft.textMark?.rendered, onGenerated: {
                            guard saveToInbox, !exitHandled, revision == currentRevision else { return }
                            model.save(to: inboxStore, revision: revision, isPrivate: originTaint)
                        })
            if dropsSources { history.reset(to: draft) }
        }
    }

    /// After a failed attempt with the sources still staged this repeats that attempt;
    /// otherwise it stages again and then shows the editor, never a video on its own.
    private func retry() {
        if draft != nil, !model.sources.isEmpty, mode == .trailer || draft?.music != nil {
            let requested = currentDraft()
            draft = requested
            apply(requested)
        } else {
            model.start(items: items, service: service, mode: mode, keepsInputOrder: keepsSelectionOrder)
        }
    }

    /// Switches the editor between 예고편 and 뮤직비디오 in place. The sources, their order,
    /// the music and its options stay in the draft; only the plan rules change. Going to
    /// 예고편 first runs the real highlight analysis for sources that were never analysed
    /// (a session opened as 뮤직비디오); nothing is exported until the user applies.
    private func changeMode(_ next: VideoTrailerMode) {
        guard next != mode, !model.isBusy else { return }
        guard next == .trailer else {
            mode = next
            model.useMode(next)
            return
        }
        let baseline = model.sources
        model.analyzeHighlights { analyzed in
            guard !exitHandled, mode != .trailer else { return }
            mode = .trailer
            guard var current = draft else { return }
            current.sources = TrailerSceneEditor.reconcileSources(
                draftSources: current.sources,
                stagedSources: model.sources,
                timingBaseline: baseline
            )
            if analyzed || current.total <= 0 {
                current.clipLength = model.recommendedClipLength
                current.total = VideoTrailerBatchPlan.recommendedTotal(sources: current.sources, clipLength: current.clipLength)
                if let music = current.music, music.policy == .fitMusic { current.total = music.fittedDuration }
            }
            draft = current
        }
    }

}

private struct TrailerOutputFileService: RemoteFileService {
    let url: URL
    /// 공유·저장에 보이는 이름. 폰하드 저장 이름과 같은 yyMMdd-HHmmss-예고편/뮤비.mp4다.
    var name = "예고편.mp4"
    let connection = RemoteConnection(id: UUID(uuidString: "8409962E-C55D-4B8E-92C9-876708AD3945")!,
        name: "예고편", kind: .synology, host: "localhost", username: "")
    var item: RemoteFileItem {
        RemoteFileItem(connectionID: connection.id, path: url.path, name: name, kind: .file,
            size: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
            modifiedAt: nil, contentTypeIdentifier: "public.mpeg-4")
    }
    func list(directory path: String?) async throws -> [RemoteFileItem] { [item] }
    func download(_ item: RemoteFileItem) async throws -> URL {
        guard item.path == url.path, FileManager.default.fileExists(atPath: url.path) else { throw TrailerError.exportFailed }
        return url
    }
    func testConnection() async throws { _ = try await download(item) }
}

/// A video's real displayed size (natural size with its preferred transform applied), nil
/// without a video track. Loads only the track metadata, never frames.
func trailerOrientedVideoSize(url: URL) async throws -> CGSize? {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
    let naturalSize = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    let oriented = CGRect(origin: .zero, size: naturalSize).applying(transform)
    return CGSize(width: abs(oriented.width), height: abs(oriented.height))
}

/// 영상 편집기 안에서 완성 영상(RemotePreviewView)을 볼 때 재생기와 위치·재생 상태를 전체 화면 전환에도 유지하는 전용 소유자.
@MainActor
private final class TrailerOutputPlaybackOwner {
    private(set) var cachedURL: URL?
    private var cachedModel: RemotePreviewViewModel?

    func model(for url: URL, name: String) -> RemotePreviewViewModel {
        if let cachedModel, cachedURL == url {
            return cachedModel
        }
        cleanup()
        let previewService = TrailerOutputFileService(url: url, name: name)
        let newModel = RemotePreviewViewModel(
            items: [previewService.item],
            relatedItems: [previewService.item],
            initialItemID: previewService.item.id,
            service: previewService
        )
        newModel.pauseForLifecycle()
        cachedURL = url
        cachedModel = newModel
        return newModel
    }

    func cleanup() {
        cachedModel?.tearDown()
        cachedModel = nil
        cachedURL = nil
    }
}

/// 대형 프리뷰: 완성 영상이 있으면 RemotePreviewView로 재생하고, 준비 중일 때는 선택/첫 미디어의 커버와 사진 카메라 모션 플랜을 화면 비율에 맞춰 실시간으로 보여준다.
private struct TrailerWorkspacePreview: View {
    let outputURL: URL?
    var retainedModel: RemotePreviewViewModel? = nil
    let firstSource: VideoTrailerSource?
    /// The first video in the current order: 원본 follows its orientation-correct ratio.
    let firstVideo: VideoTrailerSource?
    let aspectRatio: OutputAspectRatio?
    let isBusy: Bool
    let status: String
    let error: String?
    let exportProgress: Double?
    let joinProgress: (completed: Int, total: Int)?
    let accessoryControls: AnyView?
    let onClose: () -> Void
    var isFullscreen = false
    var onCancel: () -> Void = {}
    var onRetry: () -> Void = {}
    var previewSceneDuration: Double = 3.0
    var previewFraming: VideoTrailerImageClip.Framing? = nil
    /// 완성 영상이 없을 때 원본 위에 그릴 장면 자막. 완성 영상에는 이미 같은 자막이 들어 있어 겹쳐 그리지 않는다.
    var previewCaption: TrailerCaption? = nil
    /// 완성 영상의 공유 이름(yyMMdd-HHmmss-예고편/뮤비.mp4).
    var outputName = "예고편.mp4"
    /// 바뀔 때마다 재생을 그 자리에서 멈춘다(전체 화면 들어가기·나오기).
    var pauseRequest = 0
    /// 영상 장면의 정지 화면 시각. nil이면 분석한 하이라이트 시각.
    var stillTime: Double? = nil
    /// Mac 타임라인과 연결되는 재생 위치/탐색 다리.
    var timelineBridge: TrailerTimelineBridge? = nil
    /// 완성 영상이 없을 때 사진·타이틀 카드 초안을 시계로 재생하는 입력. 영상 장면이 있으면 nil.
    var draftPreview: TrailerDraftPreviewInput? = nil

    @State private var previewImage: UIImage?
    /// Mac 미리보기 전체 높이 창: 틀을 키우지 않고 화면 비율에 맞춘 크기까지만 차지해 아래 도구줄이 그림에 바로 붙는다.
    var hugsPicture = false
    @State private var loadedSourceID: Int?
    @State private var firstVideoSize: (id: Int, size: CGSize)?
    @State private var photoMotionPlan: VideoTrailerImageClip.CameraMotionPlan?
    @State private var photoMotionStartDate = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum SwipeDismissLock: Equatable {
        case undetermined
        case downward
        case lockedOther
    }
    @State private var swipeDismissLock: SwipeDismissLock = .undetermined

    /// Same sizing rule as the export: a chosen ratio's real size, otherwise 원본 = the first
    /// video's own ratio (photos only: the first photo's), 16:9 only until that is known.
    private var aspectSize: CGSize {
        if let aspectRatio { return aspectRatio.renderSize }
        if let firstVideo {
            if let loaded = firstVideoSize, loaded.id == firstVideo.id { return OutputAspectRatio.renderSize(for: loaded.size) }
        } else if let firstSource, firstSource.isImage, let previewImage {
            return OutputAspectRatio.renderSize(for: previewImage.size)
        }
        return CGSize(width: 16, height: 9)
    }

    private var photoPlanTaskKey: String {
        guard let firstSource, firstSource.isImage else { return "non-image" }
        let durationTicks = Int64((max(0.04, previewSceneDuration) * 600).rounded())
        let framingPart = previewFraming.map { "\($0.fitsFrame ? "fit" : "fill"):\($0.offsetX):\($0.offsetY)" } ?? "auto"
        let hasImage = previewImage != nil ? "1" : "0"
        return "\(firstSource.id):\(firstSource.name):\(durationTicks):\(Int(aspectSize.width))x\(Int(aspectSize.height)):\(framingPart):\(hasImage)"
    }

    var body: some View {
        ZStack {
            if isFullscreen {
                Color.black.ignoresSafeArea()
            }
            if let outputURL {
                let previewService = TrailerOutputFileService(url: outputURL, name: outputName)
                // The only output caller (makeArea) already gives this an explicit height, so the
                // player takes the whole bounded pane. SharedVideoPlayerSurface letterboxes the video
                // with .resizeAspect, and the controls use the full pane width instead of a 9:16
                // column that can shrink to ~40pt at the 72pt minimum height. Export size is unchanged.
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(TrailerPictureHug(enabled: hugsPicture, aspect: aspectSize))
                    .overlay {
                        RemotePreviewView(
                            item: previewService.item,
                            sequentialItems: [previewService.item],
                            service: previewService,
                            accessoryControls: accessoryControls,
                            onClose: onClose,
                            playbackSuspended: isBusy,
                            // 완성 직후에도 스스로 재생하지 않는다. 재생은 사용자가 누를 때만.
                            initiallyPaused: true,
                            pauseRequest: pauseRequest,
                            // 편집기 안에서는 닫기·제목이 이미 위에 있어 작은 컨트롤만, 전체 화면은 전체 컨트롤.
                            editorCompact: !isFullscreen,
                            timelineBridge: timelineBridge,
                            retainedViewModel: retainedModel
                        )
                        .id(outputURL)
                    }
            } else if let draftPreview, let timelineBridge, !isBusy, error == nil {
                TrailerDraftPreviewPlayer(input: draftPreview, aspectRatio: aspectRatio, bridge: timelineBridge)
            } else if let firstSource {
                Color.black
                    .aspectRatio(aspectSize.width / aspectSize.height, contentMode: .fit)
                    .overlay {
                        if let previewImage {
                            if firstSource.isImage {
                                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isBusy || reduceMotion)) { timeline in
                                    GeometryReader { proxy in
                                        let clipDuration = max(0.04, previewSceneDuration.isFinite && previewSceneDuration > 0 ? previewSceneDuration : 3.0)
                                        let cycleDuration = clipDuration + 0.35
                                        let elapsed = max(0.0, timeline.date.timeIntervalSince(photoMotionStartDate))
                                        let progress = reduceMotion
                                            ? 0.5
                                            : min(1.0, elapsed.truncatingRemainder(dividingBy: cycleDuration) / clipDuration)
                                        let activePlan = photoMotionPlan ?? VideoTrailerImageClip.fallbackCameraMotionPlan(
                                            imageSize: previewImage.size,
                                            duration: clipDuration,
                                            renderSize: aspectSize,
                                            seed: VideoTrailerImageClip.stableSeedInt(for: firstSource.name),
                                            sourceIdentity: firstSource.name,
                                            framing: previewFraming
                                        )
                                        let sample = activePlan.sample(at: progress, in: proxy.size)
                                        ZStack(alignment: .topLeading) {
                                            Image(uiImage: previewImage)
                                                .resizable()
                                                .frame(width: sample.drawSize.width, height: sample.drawSize.height)
                                                .offset(x: sample.drawOrigin.x, y: sample.drawOrigin.y)
                                        }
                                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                                        .clipped()
                                    }
                                }
                            } else {
                                Image(uiImage: previewImage)
                                    .resizable()
                                    .scaledToFit()
                            }
                        } else {
                            Image(interfaceSystemName: firstSource.isImage ? "photo" : "film", pointSize: ui(36))
                                .font(.system(size: ui(36)))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    .overlay {
                        if let previewCaption { CaptionOverlayView(caption: previewCaption) }
                    }
                    .overlay(alignment: .bottomLeading) {
                        // 자막이 있으면 파일 이름을 그리지 않는다. 이름은 인스펙터에 이미 있고 자막과 겹친다.
                        if previewCaption == nil {
                            Text(firstSource.name)
                                .font(.ui(.caption2).weight(.medium))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, ui(6))
                                .padding(.vertical, ui(3))
                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: ui(4)))
                                .padding(ui(8))
                        }
                    }
                    .task(id: "\(firstSource.id)-\(Int((stillTime ?? -1) * 2))") {
                        if loadedSourceID != firstSource.id || (!firstSource.isImage && stillTime != nil) {
                            previewImage = nil
                            photoMotionPlan = nil
                            loadedSourceID = firstSource.id
                        }
                        guard previewImage == nil else { return }
                        if firstSource.isImage {
                            if let loaded = await trailerThumbnailImage(at: firstSource.url, maxPixelSize: 1024), !Task.isCancelled {
                                previewImage = loaded
                                photoMotionStartDate = Date()
                            }
                        } else {
                            let asset = AVURLAsset(url: firstSource.url)
                            let generator = AVAssetImageGenerator(asset: asset)
                            generator.appliesPreferredTrackTransform = true
                            generator.maximumSize = CGSize(width: 1024, height: 1024)
                            let time = CMTime(seconds: stillTime ?? firstSource.plan.analysis.peakTime, preferredTimescale: 600)
                            if let frame = try? await generator.image(at: time), !Task.isCancelled {
                                previewImage = UIImage(cgImage: frame.image)
                            }
                        }
                    }
                    .task(id: photoPlanTaskKey) {
                        guard firstSource.isImage, let image = previewImage else {
                            photoMotionPlan = nil
                            return
                        }
                        let sourceURL = firstSource.url
                        let sourceName = firstSource.name
                        let imageSize = image.size
                        let duration = max(0.04, previewSceneDuration.isFinite && previewSceneDuration > 0 ? previewSceneDuration : 3.0)
                        let targetRenderSize = aspectSize
                        let framing = previewFraming
                        let seed = VideoTrailerImageClip.stableSeedInt(for: sourceName)
                        let planTask = Task.detached(priority: .userInitiated) {
                            try? VideoTrailerImageClip.cameraMotionPlan(
                                imageURL: sourceURL,
                                imageSize: imageSize,
                                duration: duration,
                                renderSize: targetRenderSize,
                                seed: seed,
                                sourceIdentity: sourceName,
                                framing: framing
                            )
                        }
                        let computed = await withTaskCancellationHandler {
                            await planTask.value
                        } onCancel: {
                            planTask.cancel()
                        }
                        guard !Task.isCancelled else { return }
                        photoMotionPlan = computed ?? VideoTrailerImageClip.fallbackCameraMotionPlan(
                            imageSize: imageSize,
                            duration: duration,
                            renderSize: targetRenderSize,
                            seed: seed,
                            sourceIdentity: sourceName,
                            framing: framing
                        )
                        photoMotionStartDate = Date()
                    }
            } else {
                Color(uiColor: .tertiarySystemFill)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        VStack(spacing: ui(8)) {
                            ProgressView()
                            Text(status.isEmpty ? "미디어를 불러오는 중…" : status)
                                .font(.ui(.footnote))
                                .foregroundStyle(.secondary)
                        }
                    }
            }

        }
        .task(id: "\(firstVideo?.id ?? -1)-\(aspectRatio == nil)") {
            // Reads only the track's size and transform, once per first video; the
            // task is cancelled with the view or when the first video changes.
            guard aspectRatio == nil, let firstVideo else { return }
            if let size = try? await trailerOrientedVideoSize(url: firstVideo.url), !Task.isCancelled {
                firstVideoSize = (firstVideo.id, size)
            }
        }
        .overlay {
            if isBusy || error != nil {
                // 만드는 동안에는 위의 소리 없는 정지 장면이 보이도록 아래쪽만 살짝 가린다.
                ZStack {
                Color.black.opacity(isBusy ? 0.2 : 0.65)
                VStack(spacing: ui(8)) {
                    if isBusy {
                        if let progress = exportProgress {
                            TrailerExportProgress(progress: progress).tint(.white)
                        } else if let joinProgress = joinProgress {
                            TrailerJoinProgressBar(completed: joinProgress.completed, total: joinProgress.total).tint(.white)
                        } else {
                            ProgressView().tint(.white)
                        }
                    }
                    Text(error ?? status)
                        .font(.ui(.footnote))
                        .foregroundStyle(error != nil ? .red : .white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, ui(16))
                    if isBusy {
                        Button("취소", action: onCancel).buttonStyle(.bordered).tint(.white)
                    } else if error != nil {
                        Button("다시 시도", action: onRetry).buttonStyle(.bordered).tint(.white)
                    }
                }
                .padding(ui(12))
                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: ui(12)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isBusy ? .bottom : .center)
                .padding(isBusy ? ui(8) : 0)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : ui(12), style: .continuous))
        .overlay(alignment: .topTrailing) {
            if isFullscreen && outputURL == nil {
                Button(action: onClose) {
                    Label("전체 화면 닫기", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).frame(minHeight: 44)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(ui(16))
                .accessibilityLabel("전체 화면 나가기")
            }
        }
        .simultaneousGesture(
            (isFullscreen && outputURL == nil) ? DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if swipeDismissLock == .undetermined {
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if hypot(dx, dy) >= 12 {
                            if dy > 0 && dy > abs(dx) * 1.5 {
                                swipeDismissLock = .downward
                            } else {
                                swipeDismissLock = .lockedOther
                            }
                        }
                    }
                }
                .onEnded { value in
                    if swipeDismissLock == .downward,
                       value.translation.height >= 120 {
                        onClose()
                    }
                    swipeDismissLock = .undetermined
                } : nil
        )
        .onChange(of: isFullscreen) { current in
            if !current {
                swipeDismissLock = .undetermined
            }
        }
        .onChange(of: outputURL) { _ in
            swipeDismissLock = .undetermined
        }
        .onDisappear {
            swipeDismissLock = .undetermined
        }
    }
}

/// 켜면 주어진 화면 비율에 맞는 크기까지만 차지한다(제안된 폭·높이 안에서). 꺼져 있으면 아무것도 바꾸지 않는다.
private struct TrailerPictureHug: ViewModifier {
    let enabled: Bool
    let aspect: CGSize

    func body(content: Content) -> some View {
        if enabled {
            content.aspectRatio(aspect.width / max(1, aspect.height), contentMode: .fit)
        } else {
            content
        }
    }
}

/// The editor bound to the caller's draft. It arrives with the draft it opened on, so its
/// first frame already has content even before the caller's own state reaches this view.
private struct TrailerSettingsHost: View {
    let mode: VideoTrailerMode
    @Binding var draft: TrailerSettingsDraft?
    let opening: TrailerSettingsDraft
    let skippedCount: Int
    var recoveredCount: Int = 0
    let isBusy: Bool
    /// 구버전 저장본의 소리 분석을 다시 하는 중: 끝나기 전에는 자동 추천을 다시 고르지 않는다(Android와 같은 게이트).
    var legacyAnalysisPending = false
    let status: String
    let exportProgress: Double?
    let joinProgress: (completed: Int, total: Int)?
    let outputURL: URL?
    let error: String?
    let onModeChange: (VideoTrailerMode) -> Void
    let onClose: () -> Void
    let onDiscard: () -> Void
    let onSave: (() -> Void)?
    let isSaved: Bool
    let apply: (TrailerSettingsDraft) -> Void
    var selectedSceneID: Binding<Int?> = .constant(nil)
    var chrome = TrailerEditorChrome()
    @ObservedObject var captionDraft: TrailerCaptionDraft
    let isOutputCurrent: Bool
    let renderPlan: [VideoTrailerScene]
    let outputName: String
    let savedFilename: String?
    private var themeRefresh = ThemeRefresh()

    var body: some View {
        let _ = themeRefresh.theme
        let binding = Binding(get: { draft ?? opening }, set: { draft = $0 })
        VideoTrailerSettings(
            mode: mode, sources: binding.sources, total: binding.total,
            clipLength: binding.clipLength, skippedCount: skippedCount,
            recoveredCount: recoveredCount,
            aspectRatio: binding.aspectRatio, music: binding.music,
            showingDuration: binding.showingDuration, showingClipLength: binding.showingClipLength,
            isBusy: isBusy, legacyAnalysisPending: legacyAnalysisPending, status: status,
            exportProgress: exportProgress, joinProgress: joinProgress,
            outputURL: outputURL, error: error,
            onModeChange: onModeChange, onClose: onClose, onDiscard: onDiscard,
            onSave: onSave, isSaved: isSaved,
            regenerate: { apply(draft ?? opening) },
            scenes: binding.scenes, nextSceneID: binding.nextSceneID, selectedSceneID: selectedSceneID,
            chrome: chrome, captionDraft: captionDraft,
            isOutputCurrent: isOutputCurrent, renderPlan: renderPlan, outputName: outputName,
            savedFilename: savedFilename,
            introCard: binding.introCard,
            outroCard: binding.outroCard,
            budgetTarget: binding.budgetTarget,
            clipChoiceExplicit: binding.clipChoiceExplicit, projectSceneSeconds: binding.projectSceneSeconds,
            voiceovers: binding.voiceovers, textMark: binding.textMark
        )
        .scrollContentBackground(isPorcelain ? .hidden : .automatic)
        .background(isPorcelain ? PorcelainMetrics.paper : Color.clear)
    }

    @AppStorage(AppThemePreference.storageKey) private var themeRawValue = AppThemePreference.light.rawValue
    /// 6개 테마 공통 바탕.
    private var isPorcelain: Bool { true }
}

private enum TrailerOrderChoice {
    case chronological, added, random
}

private struct VideoTrailerSettings: View {
    let mode: VideoTrailerMode
    // Every binding is the caller's draft: nothing here is lost when this view goes away.
    @Binding var sources: [VideoTrailerSource]
    @Binding var total: Double
    @Binding var clipLength: Double
    let skippedCount: Int
    var recoveredCount: Int = 0
    @Binding var aspectRatio: OutputAspectRatio?
    /// Draft only: the session's music changes after a new video is actually made.
    @Binding var music: TrailerMusicSelection?
    @Binding var showingDuration: Bool
    @Binding var showingClipLength: Bool
    let isBusy: Bool
    /// 구버전 저장본의 소리 분석을 다시 하는 중: 끝나기 전에는 자동 추천을 다시 고르지 않는다(Android와 같은 게이트).
    var legacyAnalysisPending = false
    let status: String
    let exportProgress: Double?
    let joinProgress: (completed: Int, total: Int)?
    let outputURL: URL?
    let error: String?
    let onModeChange: (VideoTrailerMode) -> Void
    let onClose: () -> Void
    let onDiscard: () -> Void
    let onSave: (() -> Void)?
    let isSaved: Bool
    let regenerate: () -> Void
    @Binding var scenes: [TrailerEditScene]?
    @Binding var nextSceneID: Int
    @Binding var selectedSceneID: Int?
    let chrome: TrailerEditorChrome
    @ObservedObject var captionDraft: TrailerCaptionDraft
    /// 완성 영상이 지금 편집 상태로 만들어졌는지. 아니면 영상은 보이지도 저장되지도 않는다.
    let isOutputCurrent: Bool
    /// 지금 렌더가 시작 때 고정한 장면들. 진행 중 소리 없는 정지 장면을 차례로 보여 준다.
    let renderPlan: [VideoTrailerScene]
    let outputName: String
    let savedFilename: String?
    @Binding var introCard: TrailerTitleCard
    @Binding var outroCard: TrailerTitleCard
    @Binding var budgetTarget: Double?
    @Binding var clipChoiceExplicit: Bool
    @Binding var projectSceneSeconds: Double?
    @Binding var voiceovers: [TrailerVoiceoverTake]
    @Binding var textMark: MovieTextMark?
    @EnvironmentObject private var inboxStore: SharedInboxStore
    @AppStorage(AppThemePreference.storageKey) private var selectedThemeRawValue = AppThemePreference.light.rawValue
    @State private var showingMusicPicker = false
    /// The finished video fills the whole window. The same preview view (and so the same
    /// player, position and play/pause state) stays in the tree; only its siblings go away.
    @State private var isPreviewFullscreen = false
    @State private var confirmingDiscard = false
    @State private var showingCollectionAdd = false
    /// Bottom edge of the window's usable area (window height minus its bottom safe area), in
    /// the window's own coordinates. Zero until the window has reported it.
    @State private var windowUsableBottom: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draggedSourceID: Int?
    @State private var dragLocation = CGPoint.zero
    @State private var dragAnchor = CGSize.zero
    @State private var sourceFrames: [Int: CGRect] = [:]
    @State private var sourceImages: [Int: UIImage] = [:]
    @State private var revealedSourceID: Int?
    @State private var appliedOrder: (choice: TrailerOrderChoice, ids: [Int])?
    /// 스토리보드에서 여러 장면을 고른 상태. 화면에만 있고 저장하지 않는다.
    @State private var selectedSceneIDs: Set<Int> = []
    /// 클립 탭 툴바가 켠 다중 선택 모드. 격자와 공유한다.
    @State private var isSelectingScenes = false
    @State private var timingBaselines: [Int: (start: Double, length: Double)] = [:]
    @State private var showingSceneMoveSheet = false
    @State private var sceneMoveTarget = "1"
    /// 미리보기 아래 그립으로 고른 높이. nil이면 본문 높이에 맞춘 기본 높이다.
    @State private var previewHeight: CGFloat?
    @State private var gripStartHeight: CGFloat?
    /// Mac 편집기 왼쪽 클립 목록이 차지하는 폭 비율. 기본 45/55이고 기기에 저장된다.
    @AppStorage("trailer.editor.clipListRatio") private var clipListRatio = 0.45
    #if targetEnvironment(macCatalyst)
    /// Mac 편집기에서 왼쪽 전체 높이를 차지하는 창. 나머지 두 창은 오른쪽 위·아래에 놓인다.
    enum MacEditorLayout: String, CaseIterable, Identifiable {
        case clips, preview, settings
        var id: String { rawValue }
        var title: String {
            switch self {
            case .clips: return "길이·클립"
            case .preview: return "미리보기"
            case .settings: return "설정"
            }
        }
        var defaultRatio: Double {
            switch self {
            case .clips: return 0.45
            case .preview: return 0.55
            case .settings: return 0.40
            }
        }
    }
    private enum InspectorTimeTarget { case project(MovieProjectTimeTarget), scene(Int) }
    @State private var inspectorTimeTarget: InspectorTimeTarget?
    @State private var explicitlySelectedMacSceneID: Int?
    @AppStorage("trailer.editor.leftPane") private var macLayoutRaw = MacEditorLayout.clips.rawValue
    /// 클립 배치의 가로 비율은 기존 clipListRatio 값을 그대로 쓴다. 나머지 배치는 따로 저장한다.
    @AppStorage("trailer.editor.leftRatio.preview") private var previewLayoutRatio = 0.55
    @AppStorage("trailer.editor.leftRatio.settings") private var settingsLayoutRatio = 0.40
    /// 미리보기가 왼쪽일 때 오른쪽 위(클립)가 차지하는 높이 비율.
    @AppStorage("trailer.editor.rightSplitRatio") private var rightSplitRatio = 0.5
    /// 가운데 미리보기 왼쪽의 좁은 클립 줄이 차지하는 폭 비율(전체 폭 기준).
    @AppStorage("trailer.editor.railWidthRatio") private var railWidthRatio = 0.18
    #endif
    @AppStorage("trailer.editor.clipListMode") private var clipListModeRaw = TrailerClipListMode.detail.rawValue
    /// 전체 화면 들어가기·나오기마다 늘려 재생을 그 자리에서 멈춘다.
    @State private var pauseRequest = 0
    /// 음악·화면 설정을 바꾼 뒤 내보내기 없이 초안을 다시 렌더하는 예약 작업.
    @State private var livePreviewTask: Task<Void, Never>?
    /// 지금 결과를 보는 동안 마지막으로 본 재생 위치와 재생 여부. 미리보기를 바꿔 끼운 뒤 되살린다.
    @State private var playbackMemo: (seconds: Double, playing: Bool)?
    /// 라이브 초안 렌더가 진행 중이거나 렌더가 바쁜 동안 밀려 있는 상태.
    @State private var liveRenderPending = false
    @State private var liveRestoreInFlight = false
    @State private var liveStartedSignature: LivePreviewSignature?

    private enum TrailerCardType: String, Identifiable {
        case intro = "시작 화면"
        case outro = "마지막 화면"
        var id: String { rawValue }
    }
    private struct TrailerCustomCardBackground: Equatable {
        let sourceID: Int
        let timestamp: Double?
        let image: UIImage

        func matches(sourceID: Int?, timestamp: Double?) -> Bool {
            guard self.sourceID == sourceID else { return false }
            if let ts = self.timestamp, let cardTs = timestamp {
                return abs(ts - cardTs) < 0.01
            }
            return self.timestamp == nil && timestamp == nil
        }

        func matches(card: TrailerTitleCard) -> Bool {
            guard card.usesFirstOrLastImage, let bgID = card.backgroundSourceID else { return false }
            return matches(sourceID: bgID, timestamp: card.backgroundTimestamp)
        }
    }
    @State private var cardOriginalRenderSize: CGSize?
    @State private var introCustomBackground: TrailerCustomCardBackground? = nil
    @State private var outroCustomBackground: TrailerCustomCardBackground? = nil
    @AppStorage("trailer.editor.backgroundViewMode") private var backgroundViewModeRaw = "thumbnail"
    @State private var rankedBackgroundCandidates: [TrailerBackgroundCandidate] = []
    @State private var isRankingBackgrounds = false
    @State private var backgroundRankGeneration = 0
    @State private var isAnalyzingTempo = false
    @State private var tempoNotice: String? = nil
    /// 선택 추천·잠금·타임라인 편집(다듬기·나누기·이동)의 마지막 결과. 클립 관리 옆에 보이고 선택이 바뀌면 사라진다.
    @State private var automationNotice: String? = nil
    @State private var musicFitNotice: String? = nil
    /// 정한 전체 길이를 받을 수 없을 때(한 장면도 통째로 안 들어감)의 안내.
    @State private var budgetNotice: String? = nil
    @State private var tempoTask: Task<Void, Never>? = nil

    private enum VideoTrailerTab: String, CaseIterable, Identifiable {
        case clips = "클립"
        case caption = "자막"
        case music = "음악"
        case screen = "영화 설정"
        case effects = "효과"

        var id: String { rawValue }
    }

    @State private var activeTab: VideoTrailerTab = .clips
    /// 좁은 화면에서 도구 본문만 접는다. 미리보기와 타임라인의 위치는 유지한다.
    @State private var isPhoneToolOpen: Bool = true
    @State private var showsSceneAdjustment = false
    @State private var phoneCaptionStyleOpen = false
    @State private var phoneCaptionDetailOpen = false
    /// 지금 편집 본문이 폰 폭인지. 폰 폭에서는 제목에 자리를 주려고 클립 추가를 클립 탭 안에 둔다.
    @State private var isPhoneWidth: Bool = false

    /// Mac 자막 탭 "선택 클립" 대상. nil이면 클립 관리 선택(없으면 현재 클립)을 그대로 이어받는다.
    @State private var captionTargetIDs: Set<Int>? = nil
    @StateObject private var timelineBridge = TrailerTimelineBridge()
    @State private var outputPlaybackOwner = TrailerOutputPlaybackOwner()
    @State private var columns: Int = 3
    @State private var captionScope: CaptionApplyScope = .all
    @State private var hasInitializedColumns = false
    @State private var previewingOutput: Bool = false
    @State private var exportRequested: Bool = false
    @State private var startingOutputURL: URL? = nil

    // Recomputed from the actual retained sources on every access, so removing the last
    // video, a decode-skip exclusion, retry or reopen all flip this immediately instead
    // of freezing whatever the initial items looked like.
    private var photoOnly: Bool { !sources.isEmpty && sources.allSatisfy(\.isImage) }
    private var originalTotal: Double { sources.reduce(0) { $0 + $1.duration } }
    /// The plan without music: unchanged trailer rules, or every source whole.
    private var baseProposal: [VideoTrailerScene] {
        TrailerPreparedPlan.base(mode: mode, sources: sources, total: total, clipLength: clipLength, manual: scenes)
    }
    private var baseTotal: Double { TrailerSceneEditor.outputBodyDuration(planned: baseProposal, outroLength: outroCard.isEnabled ? outroCard.duration : 0) }
    private var cardsDuration: Double {
        (introCard.isEnabled ? introCard.duration : 0.0) + (outroCard.isEnabled ? outroCard.duration : 0.0)
    }
    /// Empty when the chosen music cannot be matched within the repeat limit.
    private var proposal: [VideoTrailerScene] {
        TrailerPreparedPlan.scenes(mode: mode, sources: sources, total: total, clipLength: clipLength, music: music, manual: scenes, cardsDuration: cardsDuration)
    }
    private var musicRepeatCount: Int {
        guard let music, music.duration > 0 else { return 0 }
        return max(1, Int((baseTotal / music.duration - 0.000001).rounded(.up)))
    }
    private var firstIncludedSource: VideoTrailerSource? {
        guard let id = proposal.first?.sourceID else { return nil }
        return sources.first { $0.id == id }
    }
    private var lastIncludedSource: VideoTrailerSource? {
        guard let id = proposal.last?.sourceID else { return nil }
        return sources.first { $0.id == id }
    }
    private var cardSheetRenderSize: CGSize {
        if let explicit = aspectRatio?.renderSize { return explicit }
        if let measured = cardOriginalRenderSize { return measured }
        if let image = firstIncludedSource.flatMap({ sourceImages[$0.id] }),
           image.size.width > 0, image.size.height > 0 {
            return OutputAspectRatio.renderSize(for: image.size)
        }
        return CGSize(width: 1080, height: 1920)
    }

    /// Loads the card's background frame and the original canvas size off the main actor,
    /// even when the first/last scene's source is not selected in the grid.
    private func loadCardSheetMedia(_ cardType: TrailerCardType) async {
        let source = cardType == .intro ? firstIncludedSource : lastIncludedSource
        let scene = cardType == .intro ? proposal.first : proposal.last
        let included = proposal.compactMap { scene in sources.first { $0.id == scene.sourceID } }
        if let source, let scene {
            let time = cardType == .intro
                ? scene.start
                : max(scene.start, scene.start + scene.length - 0.5)
            let image = try? await VideoTrailerModel.extractStillImage(source: source, at: time)
            if !Task.isCancelled, let image { sourceImages[source.id] = image }
        }
        guard aspectRatio == nil, !Task.isCancelled else { return }
        var size: CGSize?
        if let video = included.first(where: { !$0.isImage }) {
            size = (try? await trailerOrientedVideoSize(url: video.url)) ?? nil
        } else if let image = included.first(where: { $0.isImage }) {
            size = try? VideoTrailerImageClip.imageSize(at: image.url)
        }
        if !Task.isCancelled, let size, size.width > 0, size.height > 0 {
            cardOriginalRenderSize = OutputAspectRatio.renderSize(for: size)
        }
    }

    private func sourceFrameReporter(id: Int) -> some View {
        GeometryReader { geometry in
            let frame: CGRect = geometry.frame(in: .named("trailerOrder"))
            Color.clear.preference(key: TrailerSourceFramesKey.self, value: [id: frame])
        }
    }

    /// 영상 만들기 영역의 고정 아래 줄. 지금 편집으로 만든 영상이 없거나 지난 것이면 "만들기" 하나만,
    /// 지금 결과가 있으면 폰하드 저장이 주 행동이고 컬렉션 추가가 보조다(공유는 플레이어 안에 있다).
    /// 렌더가 끝났다고 저장된 것은 아니다: 저장됨은 폰하드가 실제로 받은 뒤에만 표시한다.
    private func exitOutputPreview() {
        if previewingOutput {
            previewingOutput = false
            pauseRequest += 1
            outputPlaybackOwner.cleanup()
        }
    }

    /// 음악·화면 탭에서 고치는 값만 모은 서명. 자막·장면 순서·길이 같은 다른 편집은 다시 렌더하지 않는다.
    private struct LivePreviewSignature: Equatable {
        var mode: VideoTrailerMode
        var music: TrailerMusicSelection?
        var aspect: OutputAspectRatio?
        var total: Double
        var clipLength: Double
        var sceneLooks: [LiveSceneLook]
        var liveChoices: [String?]
    }

    private struct LiveSceneLook: Equatable {
        var id: Int
        var muted: Bool
        var volume: Double
        var fitsFrame: Bool
        var offsetX: Double
        var offsetY: Double
    }

    private var livePreviewSignature: LivePreviewSignature {
        LivePreviewSignature(
            mode: mode, music: music, aspect: aspectRatio, total: total, clipLength: clipLength,
            sceneLooks: (scenes ?? []).map {
                LiveSceneLook(id: $0.id, muted: $0.muted, volume: $0.volume,
                              fitsFrame: $0.fitsFrame, offsetX: $0.offsetX, offsetY: $0.offsetY)
            }, liveChoices: sources.map(\.livePhotoChoice))
    }

    private var isLiveTab: Bool { activeTab == .music || activeTab == .screen }

    private var canRenderLiveDraft: Bool {
        !sources.isEmpty && !proposal.isEmpty && !(mode == .mediaMusic && music == nil)
    }

    /// 설정을 바꾸고 잠시 멈추면 기존 내보내기 경로로 초안을 다시 만든다. 바쁘면 끝난 뒤에 한 번 더.
    private func scheduleLivePreview() {
        guard isLiveTab else { return }
        livePreviewTask?.cancel()
        livePreviewTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            startLivePreviewIfNeeded()
        }
    }

    private func startLivePreviewIfNeeded() {
        guard isLiveTab, canRenderLiveDraft, !isOutputCurrent else { return }
        guard !captionDraft.isDirty else { return }
        if isBusy {
            liveRenderPending = true
            return
        }
        liveRenderPending = true
        liveStartedSignature = livePreviewSignature
        regenerate()
    }

    /// 새 영상이 지금 결과가 되면 보이게 하고, 이전 위치로 이동한 뒤 이전에 재생 중이었을 때만 재생한다.
    private func finishLivePreviewIfNeeded() {
        guard liveRenderPending, isOutputCurrent, !isBusy, outputURL != nil else { return }
        liveRenderPending = false
        guard isLiveTab else { return }
        previewingOutput = true
        let memo = playbackMemo
        guard !liveRestoreInFlight else { return }
        liveRestoreInFlight = true
        Task { @MainActor in
            defer { liveRestoreInFlight = false }
            for _ in 0..<80 {
                if timelineBridge.hasPlayer, timelineBridge.durationSeconds > 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard timelineBridge.hasPlayer, let memo else { return }
            if memo.seconds > 0.05 { timelineBridge.seek(toSeconds: memo.seconds) }
            if memo.playing { timelineBridge.playIfPaused() }
        }
    }

    private var isRequestedExportReady: Bool {
        exportRequested &&
            !isBusy &&
            error == nil &&
            isOutputCurrent &&
            outputURL != nil &&
            outputURL != startingOutputURL
    }

    private func restoreCaptionDraftFromSelectedScene() {
        guard !captionDraft.isDirty else { return }
        guard let scenes,
              let selectedSceneID,
              let selectedScene = scenes.first(where: { $0.id == selectedSceneID }) else {
            return
        }
        captionDraft.load(selectedScene)
    }

    private func applyPendingCaptionAction() -> Bool {
        guard captionDraft.isDirty else { return true }
        if let text = captionDraft.caption?.text, text.count > 2000 {
            return false
        }
        if captionScope.isScreen {
            // 카드 문구·시간·배경 및 독립 스타일은 편집 즉시 저장된다. 본편 자막 스타일을 건드리지 않는다.
            return true
        }
        var batchCaption: TrailerCaption? = nil
        #if targetEnvironment(macCatalyst)
        let targets = captionScope == .selected ? (captionTargetBinding?.wrappedValue ?? effectiveSceneIDs) : selectedSceneIDs
        if captionScope == .selected && targets.isEmpty { return false }
        #else
        let targets = selectedSceneIDs
        #endif
        captionDraft.apply(to: &scenes, scope: captionScope, selectedIDs: targets, batchCaption: &batchCaption)
        return true
    }

    private func footerButtonLabel(title: String, systemImage: String? = nil, isProminent: Bool = false) -> some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
            }
            Text(title)
                .font(.system(size: 14, weight: isProminent ? .semibold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isProminent ? PorcelainMetrics.onAccent : .primary)
        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
        .background(
            isProminent ? PorcelainMetrics.solidAction : PorcelainMetrics.card,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isProminent ? Color.clear : PorcelainMetrics.line, lineWidth: 0.5)
        )
    }

    /// 내보내기: 적용 대기 자막을 먼저 처리하고 편집본을 저장한 뒤 같은 합성 경로로 만든다. Mac은 위쪽 오른쪽 버튼, 그 밖은 아래 막대가 쓴다.
    private func startExport() {
        guard applyPendingCaptionAction() else { return }
        // 아직 기다리는 자동 저장을 먼저 비운다.
        chrome.onSaveDraft()
        startingOutputURL = outputURL
        exportRequested = true
        regenerate()
    }

    private var exportBlocked: Bool { proposal.isEmpty || (mode == .mediaMusic && music == nil) }

    /// 아래 막대에 보일 것이 있는지. 편집 중의 내보내기는 위쪽 도구 막대에 있으므로 완성 영상 저장·공유나 저장 실패 안내만 있을 때 보인다.
    private var showsCreateBar: Bool {
        (previewingOutput && isOutputCurrent && outputURL != nil) || chrome.saveFailed
    }

    private var createBar: some View {
        let isShowingOutput: Bool = previewingOutput && isOutputCurrent && outputURL != nil
        let saveTitle: String = isSaved ? "폰하드에서 보기" : isBusy ? "폰하드에 저장 중…" : "폰하드에 저장"

        return HStack(spacing: 8) {
            if isShowingOutput, let outputURL {
                Button { if isSaved { chrome.onOpenSavedLocation() } else { onSave?() } } label: {
                    footerButtonLabel(title: saveTitle, systemImage: isSaved ? "folder" : "square.and.arrow.down", isProminent: true)
                }
                .buttonStyle(.plain)
                .disabled(isBusy || (!isSaved && onSave == nil))

                ShareLink(item: outputURL) {
                    footerButtonLabel(title: "공유", systemImage: "square.and.arrow.up", isProminent: false)
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            } else {
                // 편집 내용은 자동 저장된다. 저장에 실패했을 때만 오류와 다시 시도를 보여 준다.
                if chrome.saveFailed {
                    Button { chrome.onRetrySave() } label: {
                        footerButtonLabel(title: "저장 실패 · 다시 시도", isProminent: false)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, MacUIScale.defaultPadding ?? 16)
        .padding(.vertical, 6)
        .frame(height: 56)
        .background(.bar)
    }

    private var autoDuckToggle: some View {
        Toggle("배경음악 자동 조절", isOn: Binding<Bool>(
            get: { self.music?.autoDuck ?? true },
            set: { self.music?.autoDuck = $0 }))
            .font(.ui(.subheadline))
    }

    private var musicLevelSlider: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("배경음악 음량 \(Int(((music?.level ?? 1) * 100).rounded()))%")
                .font(.ui(.subheadline)).monospacedDigit()
            Slider(value: Binding<Double>(get: { self.music?.level ?? 1 }, set: { self.music?.level = $0 }), in: 0...1)
                .accessibilityLabel("배경음악 음량")
        }
    }

    private var autoDuckCaption: some View {
        let on: Bool = music?.autoDuck ?? true
        let text: String = on ? "원본 소리가 나는 곳에서는 음악이 작아지고, 조용한 곳과 사진에서는 커져요"
                              : "음악을 항상 같은 보통 크기로 틀어요"
        return Text(text).font(.ui(.caption)).foregroundStyle(.secondary)
    }

    private var musicHint: String? {
        guard let music else { return nil }
        guard !baseProposal.isEmpty else { return nil }
        if proposal.isEmpty {
            if music.policy == .fitMusic && cardsDuration > 0 && music.fittedDuration <= cardsDuration + 0.5 {
                return "음악 길이가 시작/마지막 화면보다 짧습니다. 화면 시간을 줄이거나 음악을 더 반복해 주세요."
            }
            return TrailerMusicError.tooManyRepeats.errorDescription
        }
        switch music.policy {
        case .fitMusic:
            if TrailerSceneEditor.keepsManualScenesAsIs(scenes) {
                // 직접 편집한 장면은 자르거나 반복하지 않는다. 장면 목록의 실제 길이(미리보기·내보내기와 같은 계획)가 그대로 결과이고 음악이 거기에 맞춰진다.
                if actualTotal > music.fittedDuration + 0.05 { return "직접 편집한 클립을 지켜 영상(\(videoTrailerTime(actualTotal)))이 음악보다 길어요 · 음악은 영상 끝까지 이어서 재생돼요" }
                if actualTotal < music.fittedDuration - 0.05 { return "직접 편집한 클립은 그대로라 영상(\(videoTrailerTime(actualTotal)))이 음악보다 짧아요 · 영상이 끝나면 음악도 멈춰요" }
                return "영상과 음악 길이가 같아요"
            }
            if baseTotal < music.fittedDuration - 0.05 { return "영상이 음악보다 짧아 장면을 처음부터 다시 이어 붙여요" }
            if baseTotal > music.fittedDuration + 0.05 { return "음악이 끝나는 곳에서 영상도 끝나요 · 뒤쪽 장면은 잘려요" }
            return "영상과 음악 길이가 같아요"
        case .loopMusic:
            return musicRepeatCount > 1 ? "음악을 \(musicRepeatCount)번 이어 틀고 영상 끝에서 멈춰요" : "영상이 끝나면 음악도 멈춰요"
        case .single:
            return baseTotal > music.duration + 0.05 ? "음악은 한 번만 나오고, 끝난 뒤에는 원본 소리만 나와요"
                : "음악은 한 번만 나오고 영상이 끝나면 멈춰요"
        }
    }
    private var actualTotal: Double {
        guard !proposal.isEmpty else { return 0 }
        let visual = TrailerSceneEditor.outputBodyDuration(planned: proposal, outroLength: outroCard.isEnabled ? outroCard.duration : 0) + cardsDuration
        return max(visual, voiceovers.compactMap(\.requiredOutputEnd).max() ?? 0)
    }
    private var sceneSummary: String {
        let cardCount = (introCard.isEnabled ? 1 : 0) + (outroCard.isEnabled ? 1 : 0)
        let totalCount = proposal.count + cardCount
        let cardSuffix = cardCount > 0 ? " (카드 \(cardCount))" : ""
        if mode == .mediaMusic { return "\(totalCount)장면\(cardSuffix)" }
        // 직접 편집한 장면은 길이가 저마다 달라 장면 수만 보인다.
        if photoOnly || scenes != nil { return "\(totalCount)장면\(cardSuffix)" }
        return "\(totalCount)장면 · \(clipLength.formatted(.number.precision(.fractionLength(0...1))))초씩\(cardSuffix)"
    }
    private var originalSummary: String {
        if mode == .mediaMusic { return "선택한 순서대로 이어 붙여요" }
        return "원본 \(trailerDurationTitle(originalTotal)) 중 \(percent.formatted(.number.precision(.fractionLength(1))))%"
    }
    private var musicSummary: String {
        guard let music else { return "음악 없음" }
        guard music.policy == .fitMusic, music.fitCount > 1 else {
            return "\(music.name) · \(videoTrailerTime(music.duration))"
        }
        return "\(music.name) · \(videoTrailerTime(music.duration)) × \(music.fitCount) = \(videoTrailerTime(music.fittedDuration))"
    }
    private var createTitle: String {
        if isBusy { return "영상을 만드는 중…" }
        if outputURL != nil {
            return mode == .mediaMusic ? "새 설정으로 영상 만들기" : "\(trailerFullDurationTitle(actualTotal)) 예고편 다시 만들기"
        }
        guard mode == .mediaMusic else { return "\(trailerFullDurationTitle(actualTotal)) 예고편 만들기" }
        return music == nil ? "음악을 골라 주세요" : "\(trailerFullDurationTitle(actualTotal)) 영상 만들기"
    }
    private var percent: Double { originalTotal > 0 ? actualTotal / originalTotal * 100 : 0 }
    // Only real video durations bound the clip length; manual maximum is longest valid remaining span;
    // photos-only base ceiling 30.
    private var maximumClipLength: Double {
        if let editScenes = scenes {
            let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let videoSpans = editScenes.filter { !$0.excluded }.compactMap { scene -> Double? in
                guard let source = byID[scene.sourceID], !source.isImage, source.duration > 0 else { return nil }
                return max(0.0, source.duration - scene.start)
            }
            if let longest = videoSpans.max(), longest > 0 {
                return longest
            }
            return 30.0
        } else {
            let videoDurations = sources.filter { !$0.isImage && $0.duration > 0 }.map(\.duration)
            if let maxDuration = videoDurations.max(), maxDuration > 0 {
                return maxDuration
            }
            return 30.0
        }
    }
    private var excludedCount: Int { sources.filter { source in !baseProposal.contains { $0.sourceID == source.id } }.count }

    private var musicSection: some View {
    VStack(alignment: .leading, spacing: ui(4)) {
        HStack {
            Text("음악").font(.ui(.subheadline).weight(.semibold))
            Spacer()
            Text(musicSummary)
                .font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        HStack(spacing: ui(5)) {
            TrailerChoiceButton(title: music == nil ? "음악 고르기" : "음악 바꾸기", selected: false) {
                showingMusicPicker = true
            }
            if music != nil {
                TrailerChoiceButton(title: "음악 없음", selected: false) { music = nil }
            }
        }
        if let music {
            HStack(spacing: ui(5)) {
                // 1. 음악길이
                let isFit = music.policy == .fitMusic
                let fitTitle = isFit ? "길이 \(music.fitCount)회" : "음악길이"
                TrailerChoiceButton(title: fitTitle, selected: isFit) {
                    chooseMusicPolicy(.fitMusic)
                }

                // 2. 음악 반복
                TrailerChoiceButton(title: "음악 반복", selected: music.policy == .loopMusic) {
                    chooseMusicPolicy(.loopMusic)
                }

                // 3. 음악한번
                TrailerChoiceButton(title: "음악한번", selected: music.policy == .single) {
                    chooseMusicPolicy(.single)
                }

                // 4. 음악템포
                Button {
                    runTempoSyncAction()
                } label: {
                    HStack(spacing: ui(3)) {
                        if isAnalyzingTempo {
                            ProgressView().scaleEffect(0.7)
                        } else {
                            Image(systemName: "metronome")
                                .font(.system(size: 11))
                        }
                        Text("음악템포")
                    }
                    .font(.ui(.footnote).weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: ui(44))
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: ui(8)))
                    .overlay { RoundedRectangle(cornerRadius: ui(8)).stroke(Color.clear, lineWidth: 1) }
                }
                .buttonStyle(.plain)
                .disabled(isAnalyzingTempo)
                .accessibilityLabel("음악템포에 맞춰 장면 전환")
            }
            autoDuckToggle
            musicLevelSlider
            Toggle("음악 서서히 시작", isOn: Binding(get: { self.music?.fadeIn ?? true }, set: { self.music?.fadeIn = $0 }))
                .font(.ui(.subheadline))
            Toggle("음악 서서히 끝내기", isOn: Binding(get: { self.music?.fadeOut ?? true }, set: { self.music?.fadeOut = $0 }))
                .font(.ui(.subheadline))
            if music.policy == .fitMusic {
                let count = max(1, music.fitCount)
                let musicWhole = music.duration * Double(count)
                // 직접 편집한 목록이 최종 계획이면 실제 영상 길이(계획 합 + 카드)가 음악과 다를 때 그 길이를 그대로 보인다.
                let differsFromMusic = TrailerSceneEditor.keepsManualScenesAsIs(scenes) && abs(actualTotal - musicWhole) > 0.05
                Text(differsFromMusic
                     ? "\(count)회 재생 · 음악 \(videoTrailerTime(musicWhole)) · 실제 영상 \(videoTrailerTime(actualTotal))"
                     : "\(count)회 재생 · 총 \(videoTrailerTime(musicWhole))")
                    .font(.ui(.caption)).foregroundStyle(Color.accentColor).monospacedDigit()
                let reserved = (scenes ?? []).filter(\.budgetExcluded).count
                let used = (scenes ?? []).filter { !$0.excluded }.count
                // 표시하는 실제 길이는 미리보기·내보내기가 쓰는 계획(`proposal`)과 같은 값이다.
                let whole = actualTotal
                let shortOfMusic = music.duration * Double(count) - whole > 0.5 && scenes != nil
                Text("장면 \(used)개 사용" + (reserved > 0 ? " · 길이에 안 들어가는 덜 중요한 \(reserved)개는 통째로 뺐어요" : " · 모든 장면이 들어가요")
                     + (shortOfMusic ? " · 실제 영상 \(videoTrailerTime(whole))" + (clipChoiceExplicit ? "(고른 클립 길이를 지켜 음악보다 짧아요)" : "(재료가 모자라 음악보다 짧아요)") : ""))
                    .font(.ui(.caption2)).foregroundStyle(reserved > 0 ? Color.orange : Color.secondary)
                Text("‘길이 \(count)회’를 다시 누르면 \(count + 1)회 재생 · 총 \(videoTrailerTime(music.duration * Double(count + 1)))로 늘어나고 뺀 장면이 다시 들어갑니다. 다른 방식을 눌렀다가 돌아오면 1회부터 시작합니다.")
                    .font(.ui(.caption2)).foregroundStyle(.secondary)
                if let musicFitNotice {
                    Text(musicFitNotice).font(.ui(.caption)).foregroundStyle(Color.orange)
                }
            }
            if let musicHint {
                Text(musicHint).font(.ui(.caption)).foregroundStyle(proposal.isEmpty ? Color.red : Color.secondary)
            }
            autoDuckCaption
        } else if mode == .mediaMusic {
            Text("음악을 골라야 영상을 만들 수 있어요").font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
    }

    private func runTempoSyncAction() {
        guard music != nil else {
            tempoNotice = "음악을 먼저 골라 주세요."
            return
        }
        guard !isAnalyzingTempo else { return }
        // 대상은 분석을 기다리기 전에 정한다: 체크로 고른 클립이 있으면 그 클립만, 없으면 모든 클립(기존 편집을 유지한 클립은 어느 쪽이든 그대로).
        // 기다리는 동안 선택이 바뀌어도 대상은 그대로이고, 장면 목록이 바뀌면 아래 서명 비교가 결과를 버린다.
        let targetIDs: Set<Int>? = isSelectingScenes && !selectedSceneIDs.isEmpty ? selectedSceneIDs : nil
        if let editScenes = scenes {
            let counts = TrailerSceneEditor.automationCounts(ids: targetIDs ?? Set(editScenes.map(\.id)), in: editScenes)
            // 포함된 클립이 하나도 없으면 비싼 분석과 맞춤 전에 이유를 알리고 끝낸다.
            guard counts.eligible + counts.protected > 0 else {
                tempoNotice = "박자에 맞출 포함된 클립이 없어요."
                return
            }
            // 시간이 모두 고정돼 박자가 바꿀 클립이 없어도 거절하지 않는다: 비싼 박자 분석 없이, 고정한 클립은 그대로 두고
            // 허용된 자동 필드만 길이·음악 맞춤으로 정리해 실제 결과를 알린다(잠금 해제를 요구하지 않는다).
            guard counts.eligible > 0 else {
                if let targetIDs {
                    fitSelectedScenesToMusic(targetIDs)
                    fitSelectedScenesToBudget(targetIDs)
                } else {
                    fitManualScenesToMusic()
                }
                syncTotalToIncludedScenes()
                tempoNotice = "\(targetIDs == nil ? "모든" : "고른") 클립 \(counts.protected)개의 길이 맞춤을 마무리했어요. \(actualResultLine)."
                return
            }

        }
        isAnalyzingTempo = true

        // 맞춤이면 비트 맞춤 전에 보호 길이 기준으로 반복 횟수와 길이를 먼저 확정한다(예산이 보호된 마지막 장면을 자르지 않게).
        // 고른 클립만 대상이면 고르지 않은 클립은 이 맞춤에서도 바뀌지 않는다.
        if let targetIDs { fitSelectedScenesToMusic(targetIDs) } else { fitManualScenesToMusic() }
        guard let music = self.music else { isAnalyzingTempo = false; return }
        let beforeSignature = TrailerDraftSignature(
            sourceIDs: sources.map(\.id), total: total, clipLength: clipLength, aspect: aspectRatio?.rawValue,
            music: music, scenes: scenes, photoRatios: sources.map(\.imageDurationRatio),
            policyVersions: sources.map(\.imageDurationPolicyVersion),
            importances: sources.map(\.isImportant),
            batchCaption: captionDraft.caption,
            introCard: introCard,
            outroCard: outroCard)

        let musicURL = music.url
        let musicDuration = music.duration
        let introOffset = introCard.isEnabled ? introCard.duration : 0.0
        let outroDuration = outroCard.isEnabled ? outroCard.duration : 0.0

        tempoTask?.cancel()
        tempoTask = Task { @MainActor in
            defer {
                isAnalyzingTempo = false
                tempoTask = nil
            }
            do {
                let beats = try await AudioAnalysisService.extractBeatOnsets(url: musicURL, maxDuration: musicDuration)
                guard !Task.isCancelled else { return }

                let currentSignature = TrailerDraftSignature(
                    sourceIDs: sources.map(\.id), total: total, clipLength: clipLength, aspect: aspectRatio?.rawValue,
                    music: self.music, scenes: scenes, photoRatios: sources.map(\.imageDurationRatio),
                    policyVersions: sources.map(\.imageDurationPolicyVersion),
                    importances: sources.map(\.isImportant),
                    batchCaption: captionDraft.caption,
                    introCard: introCard,
                    outroCard: outroCard)

                guard beforeSignature == currentSignature else { return }

                guard !beats.isEmpty else {
                    tempoNotice = "선택한 음악에서 뚜렷한 비트를 찾지 못해 장면 길이를 변경하지 않았습니다."
                    return
                }

                // 하네스와 같은 한 함수: 고른 반복 횟수 그대로, 예산(음악 끝 또는 지금 총길이)을 넘기지 않고 비트에 맞춘다.
                let currentScenes = scenes ?? TrailerPreparedPlan.seedEdits(mode: mode, sources: sources, total: total, clipLength: clipLength)
                let activeMusic = self.music ?? music
                let synced = TrailerSceneEditor.syncToBeatsWithMinimumRepeats(
                    scenes: currentScenes, sources: sources, beatOnsets: beats, music: activeMusic,
                    cardsDuration: introOffset + outroDuration, introOffset: introOffset, outroDuration: outroDuration,
                    selectedIDs: targetIDs)
                let candidateScenes = synced.scenes
                let result = synced.result

                if result.adjustedCount > 0 || candidateScenes != (scenes ?? []) {
                    if scenes == nil {
                        nextSceneID = (candidateScenes.map(\.id).max() ?? 0) + 1
                    }
                    scenes = candidateScenes
                    total = TrailerSceneEditor.outputBodyDuration(candidateScenes, outroLength: outroCard.isEnabled ? outroCard.duration : 0)
                    syncTotalToFit(self.music)
                    let unalignedNote = result.unalignedCount > 0 ? " \(result.unalignedCount)개는 원본 길이 안에서 닿는 비트가 없어 그대로 두었습니다." : ""
                    let residualNote = result.fitResidual != 0 ? " 음악 길이와 \(String(format: "%.1f", abs(result.fitResidual)))초 차이가 남았습니다." : ""
                    tempoNotice = "\(result.adjustedCount)개 장면을 원본 길이 범위 안에서 음악 비트에 맞췄습니다. 시작 위치·자막·순서는 보존됩니다.\(unalignedNote)\(residualNote) \(actualResultLine)."
                } else {
                    if result.unalignedCount > 0 {
                        tempoNotice = "원본 길이 안에서 닿는 비트가 없어 기존 길이를 유지했습니다."
                    } else {
                        tempoNotice = "모든 장면이 이미 비트 전환 위치에 맞아 길이를 변경하지 않았습니다."
                    }
                }
            } catch {
                tempoNotice = "음악 비트 분석 중 오류가 발생했습니다: \(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder
    private func sourceCell(index: Int, source: VideoTrailerSource) -> some View {
                    TrailerSourceThumbnail(source: source, number: index + 1, image: thumbnailImage(for: source.id),
                        isRevealed: revealedSourceID == source.id,
                        onTap: { revealedSourceID = revealedSourceID == source.id ? nil : source.id },
                        onRemove: {
                            revealedSourceID = nil
                            sources.removeAll { $0.id == source.id }
                        })
                        .background { sourceFrameReporter(id: source.id) }
                        .opacity(draggedSourceID == source.id ? 0.25 : 1)
                        // Mac Catalyst routes trackpad two-finger scroll through the same
                        // touch-emulation path as a click-drag; a zero-distance DragGesture
                        // here would claim that touch before the ScrollView's own pan
                        // recognizer sees it, leaving the whole sheet unscrollable. Mac
                        // instead gets the system pointer drag below, which only starts on
                        // an actual press-drag and never intercepts a hover/scroll.
                        // iPhone has no per-thumbnail SwiftUI gesture at all for the same
                        // reason: the grid's single `TrailerReorderHold` recognizer below
                        // owns the one second hold, so a short swipe stays the ScrollView's.
                        #if targetEnvironment(macCatalyst)
                        .onDrag {
                            draggedSourceID = source.id
                            return NSItemProvider(object: String(source.id) as NSString)
                        }
                        .onDrop(of: [.text], delegate: TrailerSourceDropDelegate(
                            target: source, sources: $sources,
                            draggedSourceID: $draggedSourceID, reduceMotion: reduceMotion))
                        #endif
                        .accessibilityAction(named: "앞으로 이동") { if index > 0 { sources.swapAt(index, index - 1) } }
                        .accessibilityAction(named: "뒤로 이동") { if index + 1 < sources.count { sources.swapAt(index, index + 1) } }
    }

    private var aspectSection: some View {
    VStack(alignment: .leading, spacing: ui(4)) {
        HStack {
            Text("화면 모양").font(.ui(.subheadline).weight(.semibold))
            Spacer()
            Text(aspectRatio?.title ?? "원본").font(.ui(.caption)).foregroundStyle(.secondary)
        }
        // Six equal 44pt square tiles in the order 원본/1:1/3:4/4:3/9:16/16:9 on a single row (never wraps);
        // the ratio text sits below each tile, and the row scrolls horizontally only when the width is too narrow.
        ScrollView(.horizontal, showsIndicators: false) {
        HStack(alignment: .top, spacing: ui(8)) {
            Button { aspectRatio = nil } label: {
                TrailerAspectRatioIcon(ratio: nil, isSelected: aspectRatio == nil, label: "원본")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("원본, 첫 영상 화면 비율")
            .accessibilityAddTraits(aspectRatio == nil ? .isSelected : [])
            ForEach(OutputAspectRatio.allCases) { ratio in
                Button { aspectRatio = ratio } label: {
                    TrailerAspectRatioIcon(ratio: ratio, isSelected: aspectRatio == ratio, label: ratio.rawValue)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ratio.title)
                .accessibilityAddTraits(aspectRatio == ratio ? .isSelected : [])
            }
        }
        }
    }
    }

    private var themeRefresh = ThemeRefresh()

    var body: some View {
        let _ = themeRefresh.theme
        GeometryReader { geometry in
            // On Mac Catalyst the hosting controller can be placed below the title/toolbar area
            // yet still be proposed the whole window height, so the bottom (the transport row
            // and the create bar) lands outside the window. The height actually available is
            // what remains of the window below this view's own origin.
            let originY = geometry.frame(in: .global).minY
            let available = windowUsableBottom > 0
                ? min(geometry.size.height, max(windowUsableBottom - originY, 0))
                : geometry.size.height
            editorLayout(size: CGSize(width: geometry.size.width, height: available))
                .frame(width: geometry.size.width, height: available, alignment: .top)
        }
        .background(TrailerWindowBottomReader { windowUsableBottom = $0 })
        .onAppear {
            restoreCaptionDraftFromSelectedScene()
        }
        .task(id: backgroundPreparationKey) {
            await updateBackgroundRanking()
        }
        .onChange(of: isRequestedExportReady) { ready in
            guard ready else { return }
            previewingOutput = true
            pauseRequest += 1
            exportRequested = false
        }
        .onChange(of: isOutputCurrent) { current in
            if !current {
                exitOutputPreview()
            }
        }
        .onChange(of: error != nil) { hasError in
            if hasError {
                exportRequested = false
            }
        }
        .onChange(of: activeTab) { tab in
            exitOutputPreview()
            if tab == .caption {
                restoreCaptionDraftFromSelectedScene()
            }
        }
        .onChange(of: captionDraft.isDirty) { dirty in
            if dirty {
                exitOutputPreview()
            }
        }
        .onChange(of: livePreviewSignature) { previous, current in
            #if targetEnvironment(macCatalyst)
            // Loading the saved sources and adjusting duration already update the live draft player.
            // Reserve a full background export for edits made in the music or picture controls.
            if previous.liveChoices.isEmpty && !current.liveChoices.isEmpty { return }
            if previous.mode == current.mode, previous.music == current.music, previous.aspect == current.aspect,
               previous.sceneLooks == current.sceneLooks, previous.liveChoices == current.liveChoices { return }
            #endif
            scheduleLivePreview()
        }
        .onChange(of: isBusy) { busy in
            guard !busy else { return }
            finishLivePreviewIfNeeded()
            if liveRenderPending, !isOutputCurrent {
                // 렌더 중에 설정이 또 바뀐 경우에만 한 번 더 만든다. 같은 설정이면 되풀이하지 않는다.
                if livePreviewSignature != liveStartedSignature { scheduleLivePreview() } else { liveRenderPending = false }
            }
        }
        .onChange(of: isOutputCurrent) { _ in finishLivePreviewIfNeeded() }
        .onChange(of: timelineBridge.currentSeconds) { seconds in
            #if targetEnvironment(macCatalyst)
            let followsScene = explicitlySelectedMacSceneID == nil && timelineBridge.followsPlayingScene
            #else
            let followsScene = timelineBridge.followsPlayingScene
            #endif
            if followsScene, timelineBridge.isPlaying, !captionDraft.isDirty {
                let segments = timelineSegments
                var end = 0.0
                if let next = segments.first(where: { segment in
                    end += segment.timelineLength
                    return seconds < end
                })?.sceneID, next != selectedSceneID {
                    selectedSceneID = next
                    restoreCaptionDraftFromSelectedScene()
                }
            }
            guard previewingOutput, isOutputCurrent, timelineBridge.hasPlayer else { return }
            playbackMemo = (seconds, timelineBridge.isPlaying)
        }
        .onChange(of: timelineBridge.isPlaying) { playing in
            guard previewingOutput, isOutputCurrent, timelineBridge.hasPlayer else { return }
            playbackMemo = (timelineBridge.currentSeconds, playing)
        }
        .onChange(of: error != nil) { hasError in
            if hasError { liveRenderPending = false }
        }
        .onChange(of: activeTab) { _ in
            if !isLiveTab { livePreviewTask?.cancel(); liveRenderPending = false }
        }
        .background { if isPreviewFullscreen { Color.black.ignoresSafeArea() } }
        // The hidden toolbar no longer owns Escape, so the presenting full-screen cover would
        // take it and dismiss the whole editor. While fullscreen, this responder consumes it.
        .background {
            if isPreviewFullscreen {
                TrailerFullscreenEscapeCatcher { setFullscreen(false) }
            }
        }
        .toolbar(isPreviewFullscreen ? .hidden : .automatic, for: .navigationBar)
        .fullScreenCover(isPresented: $showingMusicPicker) {
            TrailerMusicPickerView(currentID: music?.recordID) { picked in
                var next = picked
                next?.autoDuck = music?.autoDuck ?? true
                next?.level = music?.level ?? 1
                next?.fadeIn = music?.fadeIn ?? true
                next?.fadeOut = music?.fadeOut ?? true
                music = next
                syncTotalToFit(music)
                fitManualScenesToMusic()
            }
            .environmentObject(inboxStore)
        }
        .alert("이 편집을 버릴까요?", isPresented: $confirmingDiscard) {
            Button("버리기", role: .destructive, action: onDiscard)
            Button("취소", role: .cancel) { }
        } message: {
            Text("이 편집을 위해 받아 둔 사본과 폰하드에 저장하지 않은 완성 영상이 지워집니다. 원본과 폰하드에 저장한 파일은 그대로입니다.")
        }
        .alert("음악 박자 맞추기", isPresented: Binding(
            get: { tempoNotice != nil },
            set: { if !$0 { tempoNotice = nil } }
        )) {
            Button("확인", role: .cancel) { tempoNotice = nil }
        } message: {
            Text(tempoNotice ?? "")
        }
        .onDisappear {
            tempoTask?.cancel()
            tempoTask = nil
            outputPlaybackOwner.cleanup()
        }
        .onChange(of: isOutputCurrent) { _, current in
            if !current { outputPlaybackOwner.cleanup() }
        }
        .onChange(of: cardsDuration) { _, _ in
            fitManualScenesToMusic()
            refitToBudgetTarget(capOnly: false)
        }
        .onChange(of: outputURL) { _, newURL in
            if let cached = outputPlaybackOwner.cachedURL, cached != newURL {
                outputPlaybackOwner.cleanup()
            }

        }
        .navigationTitle(settingsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                // Escape resolves to this button; in fullscreen it only leaves fullscreen.
                #if targetEnvironment(macCatalyst)
                Button(action: isPreviewFullscreen ? { setFullscreen(false) } : onClose) {
                    Label(isPreviewFullscreen ? "전체 화면 닫기" : "닫기", systemImage: "xmark")
                }
                .labelStyle(.iconOnly).buttonStyle(.bordered)
                .help(isPreviewFullscreen ? "전체 화면 닫기" : "편집기 닫기")
                #else
                Button("닫기", action: isPreviewFullscreen ? { setFullscreen(false) } : onClose).uiBarFont()
                #endif
            }
            if chrome.showsAdd, !isPhoneWidth {
                ToolbarItem(placement: .primaryAction) {
                    #if targetEnvironment(macCatalyst)
                    Button(action: chrome.onAdd) { Label("클립 추가", systemImage: "plus") }
                        .labelStyle(.iconOnly).buttonStyle(.bordered).help("사진·영상 추가")
                    #else
                    // 폰 제목 줄은 좁아 글자 대신 아이콘만 둔다(접근성 이름은 그대로).
                    Button(action: chrome.onAdd) { Image(systemName: "plus") }
                        .accessibilityLabel("클립 추가")
                    #endif
                }
            }
            if !(previewingOutput && isOutputCurrent && outputURL != nil) {
                ToolbarItem(placement: .primaryAction) {
                    #if targetEnvironment(macCatalyst)
                    Menu {
                        Button(action: startExport) { Label("공유용 영상 만들기", systemImage: "square.and.arrow.up") }
                            .disabled(exportBlocked || isBusy || inspectorTimeTarget != nil)
                    } label: { Label("더 보기", systemImage: "ellipsis.circle") }
                    .labelStyle(.iconOnly).help("공유 등 더 보기")
                    #else
                    Button(isBusy ? "영상 준비 중…" : "저장·공유 선택", action: startExport)
                        .buttonStyle(.borderedProminent)
                        .disabled(exportBlocked || isBusy)
                        .accessibilityLabel("완성 영상 저장·공유 선택")
                    #endif
                }
            }
            // iPhone/iPad full-screen editor needs its own theme entry; Mac uses the global one.
            #if !targetEnvironment(macCatalyst)
            ToolbarItem(placement: .primaryAction) {
                ByungkiThemeControlButton(selectedThemeRawValue: $selectedThemeRawValue)
            }
            #endif
        }
    }

    /// 전체 화면은 같은 플레이어를 키우기만 한다(재생기는 하나라 소리가 겹치지 않는다).
    /// 타임라인 위치와 재생 상태는 그대로 유지된다.
    private func setFullscreen(_ on: Bool) {
        guard on != isPreviewFullscreen else { return }
        isPreviewFullscreen = on
    }

    /// 고정 머리글 아래 본문. 본문의 실제 크기(안전 영역·키보드가 빠진 높이)로 배치한다.
    private func editorLayout(size: CGSize) -> some View {
        #if targetEnvironment(macCatalyst)
        let phoneWidth = false
        #else
        let phoneWidth = size.width < splitLayoutMinimumWidth
        #endif
        return VStack(spacing: 0) {
            if !isPreviewFullscreen, showsProjectBar(width: size.width) {
                projectBar(showsPaneSelector: size.width >= splitLayoutMinimumWidth)
                    .padding(.horizontal, MacUIScale.defaultPadding ?? 16).padding(.vertical, ui(6))
                    .contentShape(Rectangle())
                    .zIndex(1)
                Divider()
            }
            GeometryReader { proxy in
                areaContent(size: proxy.size)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            }
            if !isPreviewFullscreen, !phoneWidth, showsCreateBar {
                Divider()
                createBar
            }
        }
        .onChange(of: phoneWidth, initial: true) { _, value in isPhoneWidth = value }
    }

    /// 폰 폭에서는 되돌리기·다시 실행이 재생 줄에 있어 빈 머리 줄을 두지 않는다.
    private func showsProjectBar(width: CGFloat) -> Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return false
        #endif
    }

    private func tabStrip(bounds: (minimum: CGFloat, preferred: CGFloat, maximum: CGFloat), currentHeight: CGFloat) -> some View {
        HStack {
            Picker("편집 탭", selection: $activeTab) {
                ForEach(VideoTrailerTab.allCases) { tab in
                    Text(tab == .caption ? "자막·구간" : tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(.horizontal, MacUIScale.defaultPadding ?? 16)
        .padding(.vertical, phoneToolGap)
        .background(PorcelainMetrics.paper)
        .contentShape(Rectangle())
    }

    #if targetEnvironment(macCatalyst)
    private func previewAndTabStrip(bodyHeight: CGFloat) -> some View {
        let base = previewBounds(bodyHeight: bodyHeight)
        // 폰은 스크롤 한 번을 최대한 쓰도록 직접 키우지 않은 기본 미리보기를 120pt 이하로 둔다(수동 최소·최대는 그대로).
        let maximumHeight = base.maximum
        let defaultHeight = min(120, maximumHeight)
        let minimumHeight = base.minimum
        let bounds = (minimum: minimumHeight, preferred: max(minimumHeight, defaultHeight), maximum: maximumHeight)
        let height = min(bounds.maximum, max(bounds.minimum, previewHeight ?? bounds.preferred))
        return VStack(spacing: 0) {
            previewSection(showsOutput: previewingOutput && isOutputCurrent,
                           showsPlayOverlay: true)
                .frame(height: isPreviewFullscreen ? bodyHeight : height)
                .frame(maxWidth: .infinity)
            if !isPreviewFullscreen {
                // 크기 조절과 더블탭은 이 작은 손잡이에서만 한다. 탭 줄에서 시작한 스와이프는 페이지 스크롤이다.
                previewGrip(current: height, bounds: bounds)
                tabStrip(bounds: bounds, currentHeight: height)
            }
        }
    }
    #endif

    #if !targetEnvironment(macCatalyst)
    /// 좁은 편집기의 타임라인: 현재 위치/전체 길이와 필름스트립. 탭·끌기는 기존 UIKit 입력 뷰가 터치로 받아 같은 다리로 탐색·재생한다.
    /// `sizeRatio`는 지금 미리보기 높이를 기본 높이로 나눈 값(1 = 기본). 기본보다 작아지면 필름이 40pt에서 24pt까지 얇아지고,
    /// 0.6 이하에서는 시계를 숨겨 내용이 위로 당겨진다(`inlineTools`일 때는 한 줄에 자리가 있어 시계를 남긴다). 재생/일시 정지 단추는 그대로 남는다.
    /// `editTools`면 Mac과 같은 편집 단추(이동·나누기·잠금·제외)와 필름스트립 아래 다듬기 줄(`sceneEditLane`)이 붙고 단추는 터치 크기가 된다.
    /// 단추는 `inlineTools`(넓은 화면)이면 재생 줄 안에, 아니면 재생 줄 아래 한 줄에 둔다. 같은 다리로 재생 위치와 선택을 읽고 편집한다.
    private func compactTimeline(sizeRatio: CGFloat, editTools: Bool = false, inlineTools: Bool = false) -> some View {
        let filmHeight = 24 + 16 * min(1, max(0, (sizeRatio - 0.5) / 0.5))
        let isCompact = sizeRatio <= 0.6
        let buttonSize = editTools ? sceneToolSize : CGSize(width: 32, height: 28)
        return VStack(spacing: isCompact ? ui(3) : ui(4)) {
            HStack(spacing: 10) {
                Button { timelineBridge.togglePlayback() } label: {
                    Image(systemName: timelineBridge.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: buttonSize.width, height: buttonSize.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!timelineBridge.hasPlayer)
                .opacity(timelineBridge.hasPlayer ? 1 : 0.5)
                .accessibilityLabel(timelineBridge.isPlaying ? "일시 정지" : "재생")
                if !isCompact || inlineTools {
                    Text("\(videoTrailerTime(timelineBridge.currentSeconds)) / \(videoTrailerTime(timelineBridge.durationSeconds))")
                        .font(.caption.monospacedDigit())
                }
                Spacer(minLength: 0)
                if editTools, inlineTools { macSceneEditButtons }
                Button { setFullscreen(!isPreviewFullscreen) } label: {
                    Image(systemName: isPreviewFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: buttonSize.width, height: buttonSize.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(timelineSegments.isEmpty || isBusy)
                .opacity((timelineSegments.isEmpty || isBusy) ? 0.5 : 1)
                .accessibilityLabel(isPreviewFullscreen ? "전체 화면 나가기" : "전체 화면")
            }
            .foregroundStyle(.white)
            if editTools, !inlineTools {
                HStack(spacing: ui(8)) { macSceneEditButtons }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
            }
            wideTimeline
                .frame(height: filmHeight)
            if editTools, let editScenes = scenes {
                sceneEditLane(editScenes)
                    .frame(height: TrailerSceneEditLane.totalHeight)
            }
        }
        .padding(.horizontal, ui(6)).padding(.vertical, isCompact ? ui(3) : ui(6))
        .frame(maxWidth: .infinity)
        .background(Color.black)
    }
    #endif

    @ViewBuilder
    private func areaContent(size: CGSize) -> some View {
        let pad: CGFloat = isPreviewFullscreen ? 0 : (MacUIScale.defaultPadding ?? 16)
        let inner = CGSize(width: max(0, size.width - pad * 2), height: max(0, size.height - pad * 2))
        let wide = size.width >= splitLayoutMinimumWidth

        if isPreviewFullscreen {
            VStack(spacing: 0) {
                previewSection(showsOutput: previewingOutput && isOutputCurrent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if (!previewingOutput || !isOutputCurrent) && !timelineSegments.isEmpty {
                    #if targetEnvironment(macCatalyst)
                    macTimelineToolbar(timelineHeight: 56, showsEditLane: false)
                    #else
                    compactTimeline(sizeRatio: 1.0)
                    #endif
                }
            }
            .frame(width: size.width, height: size.height)
            .background(Color.black.ignoresSafeArea())
        } else if wide {
            wideLayout(size: inner)
                .padding(pad)
                .onAppear {
                    if !hasInitializedColumns {
                        columns = 4
                    }
                }
        } else {
            // 폰: 위아래 바깥 여백만 줄이고(iPhone 8pt), 안쪽 크기는 같은 여백으로 계산해 틀과 어긋나지 않게 한다.
            phoneLayout(size: CGSize(width: inner.width, height: max(0, size.height - phoneVerticalPad * 2)))
                .padding(.horizontal, pad)
                .padding(.vertical, phoneVerticalPad)
                .onAppear {
                    if !hasInitializedColumns {
                        columns = 3
                    }
                }
        }
    }

    /// 가운데 미리보기·아래 전체 폭 타임라인을 쓰는 분할 배치의 최소 폭. Mac은 가장 좁은 창(800pt)에서도 타임라인이 보이도록
    /// 480pt부터 쓰고(그 아래 폭과 iPhone/iPad는 기존 640pt), 이 폭에서는 미리보기 아래에 클립 줄과 속성이 나란히 쌓인다.
    private var splitLayoutMinimumWidth: CGFloat {
        #if targetEnvironment(macCatalyst)
        return 480
        #else
        return 640
        #endif
    }

    /// 폰 편집 본문의 위아래 바깥 여백. iPhone만 8pt이고 Mac은 기존 여백 그대로다. 전역 `ui()`는 건드리지 않는다.
    private var phoneVerticalPad: CGFloat {
        #if targetEnvironment(macCatalyst)
        return MacUIScale.defaultPadding ?? 16
        #else
        return 8
        #endif
    }

    /// 폰 본문 묶음 사이 간격(미리보기 묶음 ↔ 탭 본문/클립). iPhone만 줄인다.
    private var phoneSectionGap: CGFloat {
        #if targetEnvironment(macCatalyst)
        return ui(12)
        #else
        return ui(8)
        #endif
    }

    /// 폰 클립 탭의 보기 전환과 관리줄 사이, 그리고 탭 줄의 위아래 간격. iPhone만 줄인다.
    private var phoneToolGap: CGFloat {
        #if targetEnvironment(macCatalyst)
        return ui(6)
        #else
        return ui(3)
        #endif
    }

    private var mainTimingControls: some View { projectTimeControls() }

    private func projectTimeControls(_ section: MovieTimingSection = .all, listedCount: Int? = nil,
                                     showInInspector: ((MovieProjectTimeTarget) -> Void)? = nil,
                                     openTarget: MovieProjectTimeTarget? = nil,
                                     close: (() -> Void)? = nil) -> some View {
        MovieDurationControls(section: section, includedCount: listedCount ?? (scenes ?? []).filter { !$0.excluded }.count, whole: actualTotal, sceneDefault: projectSceneSeconds, suggestedDefault: clipLength,
                              musicLength: music?.duration, strategyPlan: proposedMovieTime, defaultPlan: proposedSceneDefault,
                              makePreview: { plan in
                                  guard plan.changed else { return draftPreviewInput }
                                  return makeDraftPreview(edits: plan.edits, planned: TrailerPreparedPlan.manual(plan.edits, sources: sources), timing: plan)
                              }, aspect: aspectRatio, pausePreview: {
                                  timelineBridge.pauseHandler?()
                                  pauseRequest += 1
                              }, setWhole: changeMovieTime, setDefault: changeSceneDefault,
                              showInInspector: showInInspector, openTarget: openTarget, close: close)
    }

    private func proposedSceneDefault(_ seconds: Double) -> MovieSceneDefaultPlan {
        let edits = scenes ?? TrailerPreparedPlan.seedEdits(mode: mode, sources: sources, total: total, clipLength: clipLength, music: music)
        var plan = MovieDurationEditor.sceneDefaultPlan(seconds, previous: projectSceneSeconds, scenes: edits, sources: sources,
            intro: introCard.isEnabled ? introCard.duration : 0, outro: outroCard.isEnabled ? outroCard.duration : 0,
            voiceovers: voiceovers, music: music)
        if plan.edits == edits { plan.actual = actualTotal; plan.blocked = nil }
        return plan
    }

    private func changeSceneDefault(_ seconds: Double, plan: MovieSceneDefaultPlan) {
        guard plan.changed, plan.blocked == nil else { return }
        projectSceneSeconds = seconds
        guard scenes != plan.edits else { return }
        exitOutputPreview()
        scenes = plan.edits
        budgetTarget = nil
        total = TrailerSceneEditor.outputBodyDuration(plan.edits, outroLength: outroCard.isEnabled ? outroCard.duration : 0)
        budgetNotice = nil
    }

    @ViewBuilder
    private func selectedSceneTime(showInInspector: ((Int) -> Void)? = nil, close: (() -> Void)? = nil) -> some View {
        if let selectedSceneID, let edits = scenes, let i = edits.firstIndex(where: { $0.id == selectedSceneID }), !edits[i].excluded {
            MovieSelectedSceneTime(scene: edits[i], ordinal: i + 1, setDuration: changeClipTime,
                                   pausePreview: {
                                       timelineBridge.pauseHandler?()
                                       pauseRequest += 1
                                   }, showInInspector: showInInspector.map { action in { action(edits[i].id) } }, close: close)
                .id(edits[i].id)
        }
    }

    private var movieAuxiliaryTools: some View {
        VStack(alignment: .leading, spacing: 4) {
            Menu("재생 옵션", systemImage: "play.circle") {
                Toggle("재생하면서 다음 클립 자동 선택", isOn: $timelineBridge.followsPlayingScene)
                Toggle("마지막 클립 뒤 처음부터 재생", isOn: $timelineBridge.repeatsMovie)
            }
            if sources.contains(where: { !$0.isImage || $0.livePhotoID != nil }) {
                MovieBatchControls(sources: $sources, scenes: $scenes, nextID: $nextSceneID, clipLength: clipLength) {
                    if music?.policy == .fitMusic { music?.policy = .single; music?.fitCount = 1 }
                    exitOutputPreview()
                    syncTotalToIncludedScenes()
                }
            }
            if sources.contains(where: { $0.photoGroup != nil }) {
                Menu("비슷한 사진 묶기", systemImage: "rectangle.stack") {
                    ForEach([1, 2, 3, 4, 5, 6, 8, 10], id: \.self) { number in
                        Button(number == 1 ? "모두 표시" : String(number) + "장마다 대표 1장") {
                            materializeSceneEditsIfNeeded()
                            guard var edits = scenes else { return }
                            MoviePreset.applyGroups(interval: number, sources: sources, scenes: &edits)
                            exitOutputPreview()
                            scenes = edits
                            syncTotalToIncludedScenes()
                        }
                    }
                }.font(.caption).tint(MoviePalette.teal)
            }
        }
    }

    private func proposedMovieTime(_ seconds: Double, strategy: MovieTimeStrategy) -> MovieTimeProposal {
        let edits = scenes ?? TrailerPreparedPlan.seedEdits(mode: mode, sources: sources, total: total, clipLength: clipLength, music: music)
        return MovieDurationEditor.proposal(scenes: edits, sources: sources, current: actualTotal, target: seconds, strategy: strategy,
                                           intro: introCard.isEnabled ? introCard.duration : 0,
                                           outro: outroCard.isEnabled ? outroCard.duration : 0,
                                           voiceEnd: voiceovers.compactMap(\.requiredOutputEnd).max() ?? 0, music: music)
    }

    private func changeMovieTime(_ plan: MovieTimeProposal) {
        guard plan.changed, plan.blocked == nil else { return }
        exitOutputPreview()
        scenes = plan.edits
        introCard = timeCard(introCard, seconds: plan.introSeconds)
        outroCard = timeCard(outroCard, seconds: plan.outroSeconds)
        if let limit = plan.durationLimit {
            for i in voiceovers.indices { voiceovers[i].movieOutputLimit = limit }
        }
        nextSceneID = max(nextSceneID, (plan.edits.map(\.id).max() ?? 0) + 1)
        budgetTarget = nil
        syncTotalToIncludedScenes()
        budgetNotice = plan.limitation
    }

    private func changeClipTime(_ id: Int, seconds: Double) {
        guard selectedSceneID == id, var edits = scenes, let i = edits.firstIndex(where: { $0.id == id }), !edits[i].excluded,
              let source = sources.first(where: { $0.id == edits[i].sourceID }) else { return }
        let previousLength = edits[i].length
        MovieDurationEditor.resize(&edits[i], source: source, output: seconds)
        let actual = MovieDurationEditor.length(edits[i])
        guard abs(previousLength - edits[i].length) > 0.00001 else {
            budgetNotice = abs(actual - seconds) > 1.0 / 30 ? "이 원본에서 가능한 길이는 " + MovieDurationEditor.displayTime(actual) + "입니다." : nil
            return
        }
        exitOutputPreview()
        edits[i].manual.insert(.timing)
        scenes = edits
        budgetTarget = nil
        syncTotalToIncludedScenes()
        budgetNotice = abs(actual - seconds) > 1.0 / 30 ? "이 원본에서 가능한 클립 길이는 " + MovieDurationControls.seconds(actual) + "입니다." : nil
    }

    #if targetEnvironment(macCatalyst)
    private func phoneLayout(size: CGSize) -> some View {
        // 모든 탭이 바깥 세로 스크롤 하나를 쓴다. 미리보기·타임라인·탭은 위에서 함께 스크롤되고,
        // 클립 줄/격자는 안쪽 스크롤 없이 지연(Lazy) 컨테이너로 같은 스크롤에 이어진다.
        // 미리보기 플레이어는 항상 만들어져 있어야 하므로 지연 컨테이너 밖(일반 VStack)에 둔다.
        ScrollView {
            VStack(alignment: .leading, spacing: phoneSectionGap) {
                previewAndTabStrip(bodyHeight: size.height)
                projectTimeControls(.movie)
                if activeTab == .clips {
                    projectTimeControls(.scenes)
                    if let id = explicitlySelectedMacSceneID, id == selectedSceneID { selectedSceneTime() }
                    phoneClipsContent
                } else {
                    phoneTabContent
                }
            }
            .frame(width: size.width, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
    }
    #else
    private func phoneLayout(size: CGSize) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: phoneSectionGap) {
                draftSummary
                mainTimingControls
                touchPreview(width: size.width, height: size.height)
                phoneToolTabs
                if isPhoneToolOpen {
                    if activeTab == .clips {
                        if scenes != nil, !isSelectingScenes { sceneAdjustmentDisclosure }
                        phoneClipsContent
                    } else {
                        phoneTabContent
                    }
                }
                if showsCreateBar { createBar }
            }
            .frame(width: size.width, alignment: .leading)
            .padding(.bottom, 12)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        .accessibilityIdentifier("movieDraftScroll")
    }

    /// 클립을 바꾸거나 도구를 펼쳐도 위쪽 미리보기 크기를 바꾸지 않는다.
    private func touchPreview(width: CGFloat, height: CGFloat) -> some View {
        let preferred = min(width * 0.64, max(155, height * 0.42))
        let bounds = (minimum: CGFloat(100), preferred: preferred, maximum: max(preferred, height * 0.8))
        let pictureHeight = min(bounds.maximum, max(bounds.minimum, previewHeight ?? preferred))
        let hasOutputPlayer = previewingOutput && isOutputCurrent && outputURL != nil && renderStillContext == nil
        return VStack(spacing: 0) {
            previewSection(showsOutput: previewingOutput && isOutputCurrent, showsPlayOverlay: false)
                .frame(height: pictureHeight)
            previewGrip(current: pictureHeight, bounds: bounds)
            if !timelineSegments.isEmpty {
                phoneTransportRow(showsEditTools: scenes != nil, showsPlayback: !hasOutputPlayer)
                phoneTimeline()
            }
        }
    }

    private var draftSummary: some View {
        let saved = isSaved && isOutputCurrent
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Label("영화 초안", systemImage: "film.stack").font(.title3.bold()).foregroundStyle(MoviePalette.ink)
                    Text("\(sceneSummary) · \(trailerFullDurationTitle(actualTotal))")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    guard applyPendingCaptionAction() else { return }
                    chrome.onSaveAndExport()
                } label: {
                    Label(saved ? "저장됨" : "폰하드에 저장",
                          systemImage: saved ? "checkmark.circle.fill" : "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(MoviePalette.teal)
                .disabled(exportBlocked || isBusy || saved)
            }
            if saved, let savedFilename {
                HStack {
                    Text("폰하드 › \(savedFilename)").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Button("폰하드에서 보기", action: chrome.onOpenSavedLocation)
                        .font(.caption.weight(.semibold)).frame(minHeight: 44)
                    if !previewingOutput {
                        Button("완성 영상 보기") { previewingOutput = true }
                            .font(.caption.weight(.semibold)).frame(minHeight: 44)
                    }
                }
            }
        }
        .padding(12)
        .background(MoviePalette.mist, in: RoundedRectangle(cornerRadius: 12))
    }

    private var sceneAdjustmentDisclosure: some View {
        DisclosureGroup(isExpanded: $showsSceneAdjustment) {
            sceneAdjustmentTools.padding(.top, 8)
        } label: {
            Label("장면 정밀 조정", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 40)
        }
        .tint(PorcelainMetrics.accent)
    }

    private var sceneAdjustmentTools: some View {
        VStack(alignment: .leading, spacing: 8) {
            macSelectionHeader(projectScope: false, showsPlayhead: false)
            inspectorPane
            if let id = selectedSceneID, let scene = scenes?.first(where: { $0.id == id }),
               sources.first(where: { $0.id == scene.sourceID })?.isImage == false {
                TrailerClipInspectorView(sources: sources, scenes: $scenes, selectedID: $selectedSceneID,
                                         section: .audio)
            }
        }
    }

    /// 재생·시간 | (직접 편집 중) 앞/뒤 이동·나누기·잠금·제외 | 되돌리기·다시 실행·전체 화면 한 줄. 영상 위에는 재생 단추를 겹쳐 두지 않는다.
    /// 단추 칸은 줄 폭에 맞춰 26~30pt로 줄고(375pt 폭에서도 겹치지 않는다) 높이 40pt와 모든 단추·순서는 그대로다.
    /// 현재/전체 시간은 줄이거나 자르지 않고 온전한 폭을 먼저 가져가며, 남는 폭을 단추 칸이 나눠 쓴다.
    /// `showsPlayback`이 false(완성 영상 플레이어가 보일 때)면 재생·시간·전체 화면은 플레이어 안 조작부만 쓴다.
    private func phoneTransportRow(showsEditTools: Bool, showsPlayback: Bool) -> some View {
        HStack(spacing: 0) {
            if showsPlayback {
                Button { timelineBridge.togglePlayback() } label: {
                    Image(systemName: timelineBridge.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .sceneToolCell(compact: true, size: sceneToolSize).contentShape(Rectangle())
                }
                .disabled(!timelineBridge.hasPlayer)
                .opacity(timelineBridge.hasPlayer ? 1 : 0.5)
                .accessibilityLabel(timelineBridge.isPlaying ? "일시 정지" : "재생")
                Text("\(videoTrailerTime(timelineBridge.currentSeconds)) / \(videoTrailerTime(timelineBridge.durationSeconds))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false).layoutPriority(1)
                    .padding(.horizontal, 3)
            }
            Spacer(minLength: 0)
            if showsEditTools { sceneEditButtons(compact: true) }
            Button(action: chrome.onUndo) {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 16, weight: .semibold))
                    .sceneToolCell(compact: true, size: sceneToolSize).contentShape(Rectangle())
            }
            .disabled(!chrome.canUndo).opacity(chrome.canUndo ? 1 : 0.4)
            .accessibilityLabel("되돌리기")
            Button(action: chrome.onRedo) {
                Image(systemName: "arrow.uturn.forward").font(.system(size: 16, weight: .semibold))
                    .sceneToolCell(compact: true, size: sceneToolSize).contentShape(Rectangle())
            }
            .disabled(!chrome.canRedo).opacity(chrome.canRedo ? 1 : 0.4)
            .accessibilityLabel("다시 실행")
            if showsPlayback {
                Button { setFullscreen(true) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 14, weight: .semibold))
                        .sceneToolCell(compact: true, size: sceneToolSize).contentShape(Rectangle())
                }
                .disabled(isBusy)
                .opacity(isBusy ? 0.5 : 1)
                .accessibilityLabel("전체 화면")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .frame(height: 40)
    }

    /// 직접 조작하는 주 타임라인 하나: 눈금자(끌면 재생 위치), 필름 장면 블록(누르면 선택, 선택한 블록 양끝을 끌면 다듬기).
    @ViewBuilder
    private func phoneTimeline(extraLaneHeight: CGFloat = 0) -> some View {
        Group {
            if let editScenes = scenes {
                sceneEditLane(editScenes, showsFilmstrip: true, extraLaneHeight: extraLaneHeight)
                    .frame(height: TrailerSceneEditLane.filmstripTotalHeight + extraLaneHeight)
            } else {
                wideTimeline.frame(height: 40)
            }
        }
        .padding(4)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// 도구 탭 한 줄. 선택한 탭을 다시 누르면 아래 상세가 닫히고 열린다.
    private var phoneToolTabs: some View {
        HStack(spacing: 0) {
            ForEach(VideoTrailerTab.allCases) { tab in
                let selected = tab == activeTab
                Button {
                    if selected {
                        isPhoneToolOpen.toggle()
                    } else {
                        activeTab = tab
                        isPhoneToolOpen = true
                    }
                } label: {
                    VStack(spacing: 2) {
                        Text(tab == .caption ? "자막·구간" : tab.rawValue)
                            .font(.footnote.weight(selected ? .semibold : .regular))
                        Capsule()
                            .fill(selected && isPhoneToolOpen ? PorcelainMetrics.accent : Color.clear)
                            .frame(width: 24, height: 2)
                    }
                    .foregroundStyle(selected ? PorcelainMetrics.accent : Color.primary)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(selected ? (isPhoneToolOpen ? "누르면 상세를 닫습니다" : "누르면 상세를 엽니다") : "상세 도구를 엽니다")
            }
        }
        .frame(height: 40)
    }
    #endif

    /// 폰 클립 탭 본문: 보기 전환, 압축 관리줄, 지연 클립 줄/격자. 타이밍 인스펙터는 자막·구간 탭에 있다.
    @ViewBuilder
    private var phoneClipsContent: some View {
        VStack(alignment: .leading, spacing: phoneToolGap) {
            HStack(spacing: 8) {
                if scenes != nil {
                    Picker("목록 보기", selection: $clipListModeRaw) {
                        ForEach(TrailerClipListMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                #if !targetEnvironment(macCatalyst)
                if chrome.showsAdd {
                    Button(action: chrome.onAdd) {
                        Image(systemName: "plus.circle.fill").font(.system(size: 24))
                            .foregroundStyle(PorcelainMetrics.accent)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("클립 추가")
                }
                #endif
            }
            clipSettingsGroup(showsInspector: false, compact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        phoneClipList(embedded: true)
    }

    @ViewBuilder
    private var phoneTabContent: some View {
        switch activeTab {
        case .clips:
            // 클립 탭의 폰 레이아웃은 phoneLayout의 고정 헤더 구조가 직접 그린다.
            EmptyView()
        case .caption:
            VStack(alignment: .leading, spacing: ui(12)) {
                // 구간(시작·길이) 편집은 폰에서도 이 탭 맨 위에서 한다.
                if scenes != nil { inspectorPane }
                MovieTextMarkControl(mark: $textMark)
                captionCardA
                #if targetEnvironment(macCatalyst)
                captionCardB
                captionCardC
                #else
                if !captionScope.isScreen {
                    DisclosureGroup(isExpanded: $phoneCaptionStyleOpen) { captionCardB.padding(.top, 6) } label: {
                        Text("스타일과 글꼴").font(.subheadline.weight(.semibold))
                    }
                    DisclosureGroup(isExpanded: $phoneCaptionDetailOpen) { captionCardC.padding(.top, 6) } label: {
                        Text("세부 조절").font(.subheadline.weight(.semibold))
                    }
                }
                #endif
            }
        case .music:
            musicTabContent
        case .screen:
            screenTabContent
        case .effects:
            // 선택한 클립 머리글은 위쪽 한 곳에만 둔다.
            effectsTabContent(projectScope: nil, compactHeader: true)
        }
    }

    /// 넓은 화면: 왼쪽은 미리보기 위에 본편 클립 가로 줄, 오른쪽은 기존 편집 탭 인스펙터.
    @ViewBuilder
    private func wideLayout(size: CGSize) -> some View {
        #if targetEnvironment(macCatalyst)
        macSplitLayout(size: size)
        #else
        standardWideLayout(size: size)
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private var macLayout: MacEditorLayout { MacEditorLayout(rawValue: macLayoutRaw) ?? .clips }

    private func macRatioBinding(_ layout: MacEditorLayout) -> Binding<Double> {
        switch layout {
        case .clips: return $clipListRatio
        case .preview: return $previewLayoutRatio
        case .settings: return $settingsLayoutRatio
        }
    }

    /// Mac: 가운데 큰 미리보기, 왼쪽 좁은 클립(재료) 줄, 오른쪽 선택 영역 속성, 아래 전체 폭 타임라인(재생·나누기·잠금·되돌리기가 바로 옆).
    /// 머리글의 선택 단추 하나가 무엇을 크게 볼지 정한다: 클립 = 왼쪽 클립 줄 + 오른쪽 선택한 클립 속성, 미리보기 = 영상만 크게,
    /// 설정 = 오른쪽에 프로젝트 전체 설정(음악·화면·음성 해설). 세 영역은 항상 같은 뷰이므로 선택·재생·스크롤이 그대로 남는다.
    /// 좁은 창(980pt 미만)은 미리보기를 위에 두고 클립 줄과 속성을 그 아래에 나란히 쌓는다.
    private func macSplitLayout(size: CGSize) -> some View {
        let layout = macLayout
        let focus = layout == .preview
        let handleWidth: CGFloat = 12
        let gap: CGFloat = 8
        let bodyHeight = max(1, size.height)
        let timelineHeight: CGFloat = 56
        // 직접 편집 중이면 필름스트립 아래에 눈금자와 편집 줄이 붙는다.
        let toolbarHeight = (scenes == nil ? timelineHeight : TrailerSceneEditLane.filmstripTotalHeight) + 40
        let topHeight = max(120, bodyHeight - toolbarHeight - gap)
        let threeColumn = size.width >= 980
        let shared = max(1, size.width - handleWidth)
        let railLower = min(0.3, 200 / shared)
        let railUpper = max(railLower, min(0.35, 320 / shared))
        let railRatio = min(max(railWidthRatio, railLower), railUpper)
        let railWidth = shared * CGFloat(railRatio)
        let inspectorWidth = min(380, max(300, size.width * 0.27))
        let narrowRail: CGFloat = 200

        return VStack(spacing: gap) {
            Group {
                if focus {
                    macPreviewCard
                } else if threeColumn {
                    HStack(spacing: 0) {
                        macClipsPane
                            .frame(width: railWidth, alignment: .top)
                        TrailerSplitHandle(ratio: $railWidthRatio, totalWidth: shared, range: railLower...railUpper, defaultRatio: 0.18)
                            .frame(width: handleWidth)
                        macPreviewCard
                            .frame(maxWidth: .infinity)
                        Color.clear.frame(width: gap)
                        macInspectorPane(width: inspectorWidth)
                            .frame(width: inspectorWidth, alignment: .top)
                    }
                } else {
                    VStack(spacing: gap) {
                        // 클립 줄의 관리 단추(선택·선택 추천·잠금·삭제)가 타임라인에 가리지 않도록 줄 높이를 먼저 남긴다.
                        macPreviewCard
                            .frame(height: max(96, min(topHeight * 0.5, topHeight - 224 - gap)))
                        HStack(alignment: .top, spacing: gap) {
                            macClipsPane
                                .frame(width: narrowRail, alignment: .top)
                            macInspectorPane(width: max(1, size.width - narrowRail - gap))
                                .frame(maxWidth: .infinity, alignment: .top)
                        }
                    }
                }
            }
            .frame(width: size.width, height: topHeight, alignment: .top)
            macTimelineToolbar(timelineHeight: timelineHeight)
                .frame(height: toolbarHeight)
                .clipShape(RoundedRectangle(cornerRadius: ui(12), style: .continuous))
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // 본문 입력은 자기 영역 밖(머리글 쪽)으로 번지지 않게 가둔다.
        .clipped()
        .onAppear { normalizeMacTab() }
        .onChange(of: macLayoutRaw) { _ in
            inspectorTimeTarget = nil
            if macLayout != .clips { explicitlySelectedMacSceneID = nil }
            normalizeMacTab()
        }
        .onChange(of: chrome.projectID) { _, _ in
            inspectorTimeTarget = nil
            explicitlySelectedMacSceneID = nil
        }
        .onChange(of: selectedSceneID) { _, _ in
            if case .scene = inspectorTimeTarget { inspectorTimeTarget = nil }
        }
        .onDisappear { inspectorTimeTarget = nil }
    }

    /// 가운데 큰 미리보기. 같은 `previewSection`이라 재생·타임라인 시계는 영역이 바뀌어도 그대로다.
    private var macPreviewCard: some View {
        previewSection(showsOutput: previewingOutput && isOutputCurrent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: ui(12), style: .continuous))
    }

    /// 오른쪽에 보이는 도구 모음. 클립 영역은 선택한 클립의 구간·자막/효과, 설정 영역은 프로젝트 전체의 음악·화면·음성 해설.
    private func macInspectorTabs(projectScope: Bool) -> [VideoTrailerTab] {
        projectScope ? [.music, .screen, .effects] : [.caption, .effects]
    }

    private func macToolTitle(_ tab: VideoTrailerTab, projectScope: Bool) -> String {
        switch tab {
        case .caption: return "구간·자막"
        case .effects: return projectScope ? "음성 해설" : "효과"
        default: return tab.rawValue
        }
    }

    private func normalizeMacTab() {
        let tabs = macInspectorTabs(projectScope: macLayout == .settings)
        if !tabs.contains(activeTab), let first = tabs.first { activeTab = first }
    }

    #endif

    /// 지금 무엇을 고치고 있는지 한눈에: 선택한 클립(번호·구간·길이·잠금/제외 상태)이나 프로젝트 전체 길이.
    /// iPhone·iPad도 같은 머리글을 쓴다(선택이 없을 때의 긴 안내는 Mac만).
    @ViewBuilder
    private func macSelectionHeader(projectScope: Bool, showsPlayhead: Bool = true) -> some View {
        if projectScope {
            VStack(alignment: .leading, spacing: 2) {
                Text("프로젝트 전체 설정").font(.subheadline.weight(.semibold))
                Text("\(trailerFullDurationTitle(actualTotal)) · \(sceneSummary)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } else if let editScenes = scenes, let id = selectedSceneID,
                  let index = TrailerSceneEditor.index(of: id, in: editScenes) {
            let scene = editScenes[index]
            let rate = scene.adjustments?.rate ?? 1
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("선택한 클립 \(index + 1)").font(.subheadline.weight(.semibold))
                    if let source = sources.first(where: { $0.id == scene.sourceID }) {
                        Text(source.name).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if scene.excluded { Text("제외됨").font(.caption.weight(.semibold)).foregroundStyle(.orange) }
                }
                Text("\(videoTrailerTime(scene.length / rate)) 출력" + (rate != 1 ? " · 속도 \(String(format: "%g", rate))배" : "")
                     + (showsPlayhead ? " · 재생 위치 \(videoTrailerTime(timelineBridge.currentSeconds))" : ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("클립을 선택하세요").font(.subheadline.weight(.semibold))
                #if targetEnvironment(macCatalyst)
                Text("왼쪽 목록이나 아래 타임라인에서 클립을 누르면 여기서 고칠 수 있어요.")
                    .font(.caption).foregroundStyle(.secondary)
                #endif
            }
        }
    }

    #if targetEnvironment(macCatalyst)
    @ViewBuilder private func macInspectorPane(width: CGFloat) -> some View {
        let projectScope = macLayout == .settings
        let tabs = macInspectorTabs(projectScope: projectScope)
        let tab = tabs.contains(activeTab) ? activeTab : (tabs.first ?? .caption)
        if let target = inspectorTimeTarget {
            switch target {
            case .project(let timing):
                projectTimeControls(openTarget: timing, close: { inspectorTimeTarget = nil }).id(chrome.projectID)
            case .scene(let id):
                if selectedSceneID == id {
                    selectedSceneTime(close: { inspectorTimeTarget = nil }).id(id)
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: ui(8)) {
                    projectTimeControls(.movie, showInInspector: { inspectorTimeTarget = .project($0) })
                    if projectScope {
                        Divider()
                        macInspectorTools(tabs: tabs, tab: tab, projectScope: true)
                    } else if let id = explicitlySelectedMacSceneID, selectedSceneID == id, !isSelectingScenes {
                        Divider()
                        selectedSceneTime(showInInspector: { inspectorTimeTarget = .scene($0) })
                        DisclosureGroup("장면 상세") {
                            macInspectorTools(tabs: tabs, tab: tab, projectScope: false)
                        }
                    }
                }
                .frame(width: width, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        }
    }

    private func macInspectorTools(tabs: [VideoTrailerTab], tab: VideoTrailerTab, projectScope: Bool) -> some View {
        VStack(alignment: .leading, spacing: ui(8)) {
            Picker("편집 도구", selection: Binding(get: { tab }, set: { activeTab = $0 })) {
                ForEach(tabs) { Text(macToolTitle($0, projectScope: projectScope)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            macInspectorBody(tab, projectScope: projectScope)
        }
    }

    @ViewBuilder
    private func macInspectorBody(_ tab: VideoTrailerTab, projectScope: Bool) -> some View {
        switch tab {
        case .caption:
            VStack(alignment: .leading, spacing: ui(12)) {
                if scenes != nil { inspectorPane }
                if let id = selectedSceneID, scenes?.contains(where: { $0.id == id && !$0.excluded }) == true {
                    DisclosureGroup("이 장면의 화면 맞춤") {
                        TrailerClipInspectorView(sources: sources, scenes: $scenes, selectedID: $selectedSceneID,
                                                 aspectRatio: aspectRatio, section: .framing)
                    }
                }
                MovieTextMarkControl(mark: $textMark)
                captionCardA
                captionCardB
                captionCardC
            }
        case .music:
            musicTabContent
        case .screen:
            screenTabContent
        case .effects:
            effectsTabContent(projectScope: projectScope)
        case .clips:
            EmptyView()
        }
    }

    private var macClipsPane: some View {
        VStack(alignment: .leading, spacing: ui(8)) {
            projectTimeControls(.scenes, listedCount: scenes?.count ?? sources.count,
                                showInInspector: { inspectorTimeTarget = .project($0) })
            if scenes != nil {
                DisclosureGroup("목록 도구") {
                    Picker("목록 보기", selection: $clipListModeRaw) {
                        ForEach(TrailerClipListMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    macClipActions
                }
                .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            }
            macClipList
        }
    }

    @ViewBuilder
    private var macClipList: some View {
        if let editScenes = scenes {
            TrailerClipListView(
                scenes: editScenes, sources: sources, selectedID: selectedSceneID,
                mode: clipListMode,
                markedIDs: isSelectingScenes ? selectedSceneIDs : nil,
                onSelect: { id in
                    if isSelectingScenes {
                        if selectedSceneIDs.contains(id) { selectedSceneIDs.remove(id) } else { selectedSceneIDs.insert(id) }
                    }
                    focusClip(id)
                })
        } else {
            ScrollView {
                sourceOrderSection
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var clipListMode: TrailerClipListMode { TrailerClipListMode(rawValue: clipListModeRaw) ?? .detail }

    /// 왼쪽 목록 위의 클립 관리줄: 선택·전체선택·해제, 복사·이동·삭제. 오른쪽 인스펙터에는 두지 않는다.
    @ViewBuilder
    private var macClipActions: some View {
        if let editScenes = scenes {
            let ids = effectiveSceneIDs
            let currentIndex = TrailerSceneEditor.index(of: selectedSceneID, in: editScenes)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(isSelectingScenes
                         ? "\(selectedSceneIDs.count)개 선택"
                         : "\((currentIndex ?? -1) + 1)/\(editScenes.count)")
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                    Spacer(minLength: 4)
                    if isSelectingScenes {
                        Button("전체선택") { selectedSceneIDs = Set(editScenes.map(\.id)) }
                            .font(.subheadline.weight(.medium))
                        Button("해제") { selectedSceneIDs.removeAll() }
                            .font(.subheadline.weight(.medium))
                    }
                }
                automationControls(ids: ids, scenes: editScenes)
            }
            .sheet(isPresented: $showingSceneMoveSheet) {
                sceneMoveSheet(count: ids.count, total: editScenes.count)
            }
        }
    }

    /// 미리보기 바로 아래의 하나로 합친 타임라인 도구줄: 항상 보이는 재생/일시 정지 하나와 현재 위치/전체 길이, 그 아래 필름스트립.
    /// 미리보기와 같은 폭·같은 검은 배경이라 한 덩어리로 보이고, 재생 위치는 읽기만 하며 편집 대상(선택 클립)을 바꾸지 않는다.
    private func macTimelineToolbar(timelineHeight: CGFloat, showsEditLane: Bool = true) -> some View {
        VStack(spacing: ui(4)) {
            HStack(spacing: 10) {
                Text("\(videoTrailerTime(timelineBridge.currentSeconds)) / \(videoTrailerTime(timelineBridge.durationSeconds))")
                    .font(.caption.monospacedDigit())
                Spacer(minLength: 0)
                macUndoRedoButtons
                if showsEditLane, scenes != nil { macSceneEditButtons }
                Button { setFullscreen(!isPreviewFullscreen) } label: {
                    Image(systemName: isPreviewFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(timelineSegments.isEmpty || isBusy)
                .opacity((timelineSegments.isEmpty || isBusy) ? 0.5 : 1)
                .accessibilityLabel(isPreviewFullscreen ? "전체 화면 나가기" : "전체 화면")
            }
            .foregroundStyle(.white)
            if showsEditLane, let editScenes = scenes {
                sceneEditLane(editScenes, showsFilmstrip: true)
                    .frame(height: TrailerSceneEditLane.filmstripTotalHeight)
            } else {
                wideTimeline.frame(height: timelineHeight)
            }
        }
        .padding(.horizontal, ui(6)).padding(.top, ui(2)).padding(.bottom, ui(6))
        .frame(maxWidth: .infinity)
        .background(Color.black)
    }

    #endif

    /// 필름스트립 아래 편집 줄. 필름스트립과 같은 구간 목록을 쓰므로 시작/마지막 화면·제외된 클립·재생 위치가 서로 어긋나지 않는다.
    private func sceneEditLane(_ editScenes: [TrailerEditScene], showsFilmstrip: Bool = false, extraLaneHeight: CGFloat = 0) -> some View {
        TrailerSceneEditLane(
            segments: timelineSegments, scenes: editScenes, sources: sources,
            selectedSceneID: selectedSceneID, bridge: timelineBridge,
            showsFilmstrip: showsFilmstrip, extraLaneHeight: extraLaneHeight,
            onSelect: { focusClip($0) },
            onTrim: { id, edge, delta in trimScene(id, edge: edge, by: delta) },
            onMove: { id, step in moveSceneStep(id, step) })
    }

    /// 편집 단추 한 칸의 크기. Mac은 기존 32×28 그대로이고, 터치는 44pt다.
    private var sceneToolSize: CGSize {
        #if targetEnvironment(macCatalyst)
        return CGSize(width: 32, height: 28)
        #else
        return CGSize(width: 44, height: 44)
        #endif
    }

    #if targetEnvironment(macCatalyst)
    /// 타임라인 바로 옆의 되돌리기·다시 실행(머리글 것과 같은 동작).
    @ViewBuilder
    private var macUndoRedoButtons: some View {
        Button(action: chrome.onUndo) {
            Image(systemName: "arrow.uturn.backward").font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!chrome.canUndo).opacity(chrome.canUndo ? 1 : 0.5)
        .accessibilityLabel("되돌리기").help("마지막 편집을 되돌립니다")
        Button(action: chrome.onRedo) {
            Image(systemName: "arrow.uturn.forward").font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!chrome.canRedo).opacity(chrome.canRedo ? 1 : 0.5)
        .accessibilityLabel("다시 실행").help("되돌린 편집을 다시 적용합니다")
    }
    #endif

    /// 선택한 클립을 쓸지(포함/제외) 바꾼다. 제외해도 목록에는 남고 다시 포함할 수 있다.
    private func toggleIncluded(_ id: Int) {
        chrome.guarded {
            guard scenes != nil else { return }
            TrailerSceneEditor.update(id, in: &scenes!) { $0.excluded.toggle(); $0.budgetExcluded = false }
            syncTotalToIncludedScenes()
        }
    }

    /// 재생 줄 안의 선택 클립 편집 단추: 앞/뒤 이동, 재생 위치에서 나누기, 잠금(자동 추천 제외), 포함/제외. 편집은 재생 상태를 바꾸지 않는다.
    @ViewBuilder
    private var macSceneEditButtons: some View { sceneEditButtons(compact: false) }

    @ViewBuilder
    private func sceneEditButtons(compact: Bool) -> some View {
        let canSplit = splitLocalTime != nil && !isBusy
        let selected = scenes?.first { $0.id == selectedSceneID }
        Button { moveSceneStep(selectedSceneID ?? -1, -1) } label: {
            Image(systemName: "chevron.left.2").font(.system(size: 12, weight: .semibold))
                .sceneToolCell(compact: compact, size: sceneToolSize).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(selectedSceneID == nil || isBusy)
        .opacity(selectedSceneID == nil || isBusy ? 0.5 : 1)
        .accessibilityLabel("선택한 클립 앞으로 이동")
        .help("선택한 클립을 앞으로 한 칸 옮깁니다")
        Button { moveSceneStep(selectedSceneID ?? -1, 1) } label: {
            Image(systemName: "chevron.right.2").font(.system(size: 12, weight: .semibold))
                .sceneToolCell(compact: compact, size: sceneToolSize).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(selectedSceneID == nil || isBusy)
        .opacity(selectedSceneID == nil || isBusy ? 0.5 : 1)
        .accessibilityLabel("선택한 클립 뒤로 이동")
        .help("선택한 클립을 뒤로 한 칸 옮깁니다")
        Button { splitSelectedAtPlayhead() } label: {
            Image(systemName: "scissors").font(.system(size: 13, weight: .semibold))
                .sceneToolCell(compact: compact, size: sceneToolSize).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSplit)
        .opacity(canSplit ? 1 : 0.5)
        .accessibilityLabel("재생 위치에서 선택한 클립 나누기")
        .accessibilityHint(canSplit ? "재생 위치에서 클립을 둘로 나눕니다" : splitDisabledHint)
        .help(canSplit ? "재생 위치에서 선택한 클립을 둘로 나눕니다" : splitDisabledHint)
        Button { if let selected { toggleIncluded(selected.id) } } label: {
            Image(systemName: selected?.excluded == true ? "eye.slash" : "eye")
                .font(.system(size: 13, weight: .semibold))
                .sceneToolCell(compact: compact, size: sceneToolSize).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(selected == nil || isBusy)
        .opacity(selected == nil || isBusy ? 0.5 : 1)
        .accessibilityLabel(selected?.excluded == true ? "선택한 클립 포함" : "선택한 클립 제외")
        .help(selected?.excluded == true ? "이 클립은 영상에서 빠져 있어요. 누르면 다시 넣어요" : "이 클립은 영상에 들어가요. 누르면 영상에서 뺍니다")
    }

    /// 클립 줄을 눌렀을 때: 편집 대상을 그 클립으로 바꾸고(적용 안 한 자막이 있으면 먼저 묻는다) 미리보기를 그 클립 시작으로 옮긴다.
    private func focusClip(_ id: Int) {
        exitOutputPreview()
        func showDetails() {
            #if targetEnvironment(macCatalyst)
            explicitlySelectedMacSceneID = id
            if macLayout == .settings { macLayoutRaw = MacEditorLayout.clips.rawValue }
            #endif
        }
        if id == selectedSceneID {
            showDetails()
            seekPreview(toScene: id)
            return
        }
        chrome.guarded {
            selectedSceneID = id
            showDetails()
            restoreCaptionDraftFromSelectedScene()
            seekPreview(toScene: id)
        }
    }

    private func seekPreview(toScene id: Int) {
        let segments = timelineSegments
        guard let index = segments.firstIndex(where: { $0.sceneID == id }) else { return }
        let total = max(0.001, segments.reduce(0) { $0 + $1.timelineLength })
        let before = segments[..<index].reduce(0.0) { $0 + $1.timelineLength }
        timelineBridge.seek(toFraction: before / total)
    }

    #if !targetEnvironment(macCatalyst)
    /// 실제 편집 폭에 맞춰 미리보기와 장면 목록을 왼쪽에, 선택 장면의 속성을 오른쪽에 둔다.
    private func standardWideLayout(size: CGSize) -> some View {
        let gap: CGFloat = 12
        let rightWidth = min(480, max(300, size.width * 0.43))
        let leftWidth = max(0, size.width - rightWidth - gap)
        return HStack(alignment: .top, spacing: gap) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    draftSummary
                    mainTimingControls
                    touchPreview(width: leftWidth, height: size.height)
                    HStack {
                        Text("장면 목록").font(.headline)
                        Spacer()
                        Picker("목록 보기", selection: $clipListModeRaw) {
                            ForEach(TrailerClipListMode.allCases) { Text($0.title).tag($0.rawValue) }
                        }
                        .pickerStyle(.menu)
                    }
                    phoneClipList(embedded: true)
                }
                .frame(width: leftWidth, alignment: .leading)
            }
            .frame(width: leftWidth)
            VStack(alignment: .leading, spacing: 10) {
                Picker("편집 탭", selection: $activeTab) {
                    ForEach(VideoTrailerTab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if activeTab == .clips {
                            if !isSelectingScenes { sceneAdjustmentTools }
                            clipSettingsGroup(showsInspector: false, compact: true)
                        } else {
                            macSelectionHeader(projectScope: false)
                            wideInspectorContent
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(width: rightWidth)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }
    #endif

    /// 사진·영상·타이틀 카드로 된 초안의 재생 입력.
    private var draftPreviewInput: TrailerDraftPreviewInput? {
        makeDraftPreview(edits: scenes, planned: proposal)
    }

    private func timeCard(_ card: TrailerTitleCard, seconds: Double?) -> TrailerTitleCard {
        guard let seconds else { return card }
        var updated = card
        updated.isEnabled = seconds > 0
        if seconds > 0 { updated.duration = seconds }
        return updated
    }

    private func makeDraftPreview(edits: [TrailerEditScene]?, planned: [VideoTrailerScene], timing: MovieTimeProposal? = nil) -> TrailerDraftPreviewInput? {
        let introCard = timeCard(self.introCard, seconds: timing?.introSeconds)
        let outroCard = timeCard(self.outroCard, seconds: timing?.outroSeconds)
        let voices = voiceovers.map { original in
            var take = original
            if let limit = timing?.durationLimit { take.movieOutputLimit = limit }
            return take
        }.filter { !$0.outsideMovie }
        let segments = makeTimeline(edits: edits, planned: planned, proposedIntro: introCard, proposedOutro: outroCard)
        guard !segments.isEmpty else { return nil }
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var captions: [String: TrailerCaption] = [:]
        for segment in segments where segment.kind == .clip {
            guard let id = segment.sourceID, byID[id] != nil else { return nil }
            let caption: TrailerCaption?
            if let sceneID = segment.sceneID, let edit = edits?.first(where: { $0.id == sceneID }) {
                caption = (captionDraft.sceneID == sceneID) ? captionDraft.caption : edit.caption
            } else {
                caption = planned.first(where: { $0.sourceID == id })?.caption
            }
            if let caption, !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                captions[segment.id] = caption
            }
        }
        guard segments.contains(where: { $0.kind == .clip }) else { return nil }
        func background(_ card: TrailerTitleCard, isIntro: Bool, fallback: VideoTrailerSource?) -> UIImage? {
            guard card.usesFirstOrLastImage else { return nil }
            if let id = card.backgroundSourceID, let src = byID[id] {
                let custom = isIntro ? introCustomBackground : outroCustomBackground
                if let custom, custom.matches(card: card) {
                    return custom.image
                }
                if card.backgroundTimestamp == nil, src.isImage {
                    return sourceImages[id]
                }
                return nil
            }
            let fallbackThumb = (fallback?.id).flatMap { sourceImages[$0] }
            return fallbackThumb
        }
        return TrailerDraftPreviewInput(
            projectID: chrome.projectID,
            segments: segments, sources: sources, captions: captions,
            introCard: introCard, outroCard: outroCard,
            introBackground: background(introCard, isIntro: true, fallback: planned.first.flatMap { byID[$0.sourceID] }),
            outroBackground: background(outroCard, isIntro: false, fallback: planned.last.flatMap { byID[$0.sourceID] }),
            bodyTypography: bodyCardTypography,
            selectedSceneID: selectedSceneID,
            music: music,
            voices: voices.compactMap { take in chrome.voiceURL(take.stableID).map { TrailerComposerVoice(take: take, url: $0) } },
            missingVoiceCount: voices.filter { chrome.voiceURL($0.stableID) == nil }.count, textMark: textMark?.rendered
        )
    }

    /// 시작 화면 + 본편 클립 + 마지막 화면을 길이 비례로 잇는 타임라인 구간.
    private var timelineSegments: [TrailerTimelineSegment] { makeTimeline(edits: scenes, planned: proposal) }

    private func makeTimeline(edits: [TrailerEditScene]?, planned: [VideoTrailerScene], proposedIntro: TrailerTitleCard? = nil, proposedOutro: TrailerTitleCard? = nil) -> [TrailerTimelineSegment] {
        let introCard = proposedIntro ?? self.introCard
        let outroCard = proposedOutro ?? self.outroCard
        var result: [TrailerTimelineSegment] = []
        if introCard.isEnabled, introCard.duration > 0 {
            result.append(.init(id: "intro", kind: .intro, sceneID: nil, sourceID: nil, start: 0, length: introCard.duration))
        }
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let editScenes = edits {
            // TrailerPreparedPlan.manual과 같은 규칙으로 제외/사라진 장면을 거르고, 길이는 계획 값을 쓴다.
            let kept = editScenes.filter { edit in
                guard !edit.excluded, let source = byID[edit.sourceID] else { return false }
                return source.isImage || source.duration > 0
            }
            for (index, edit) in kept.enumerated() {
                let plannedScene = planned.indices.contains(index) && planned.count == kept.count ? planned[index] : nil
                result.append(.init(id: "scene-\(edit.id)", kind: .clip, sceneID: edit.id, sourceID: edit.sourceID,
                                    start: plannedScene?.start ?? edit.start, length: plannedScene?.length ?? edit.length,
                                    muted: plannedScene?.muted ?? edit.muted,
                                    fitsFrame: plannedScene?.fitsFrame ?? edit.fitsFrame,
                                    offsetX: plannedScene?.offsetX ?? edit.offsetX,
                                    offsetY: plannedScene?.offsetY ?? edit.offsetY,
                                    volume: plannedScene?.volume ?? edit.volume,
                                    adjustments: plannedScene?.adjustments, followsMovieTime: edit.chosenMovieTime == true))
            }
        } else {
            for scene in planned {
                result.append(.init(id: "plan-\(scene.id)", kind: .clip, sceneID: nil, sourceID: scene.sourceID,
                                    start: scene.start, length: scene.length, muted: scene.muted,
                                    fitsFrame: scene.fitsFrame, offsetX: scene.offsetX, offsetY: scene.offsetY))
            }
        }
        if outroCard.isEnabled, outroCard.duration > 0 {
            result.append(.init(id: "outro", kind: .outro, sceneID: nil, sourceID: nil, start: 0, length: outroCard.duration))
        }
        return TrailerAdvancedComposer.annotatingOverlaps(result)
    }

    private var wideTimeline: some View {
        TrailerTimelineFilmstrip(
            segments: timelineSegments,
            sources: sources,
            selectedSceneID: selectedSceneID,
            bridge: timelineBridge,
            onSelectScene: { guardedSelection.wrappedValue = $0 }
        )
    }

    /// 본편 클립만 가로로 늘어놓은 줄. 시작/마지막 화면은 자막 탭에서만 다룬다.
    @ViewBuilder
    private var wideClipStrip: some View {
        if let editScenes = scenes {
            TrailerSceneStrip(scenes: editScenes, sources: sources, selectedID: guardedSelection)
                .frame(height: 84)
        } else {
            ScrollView {
                sourceOrderSection
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 132)
        }
    }

    @ViewBuilder
    private var wideInspectorContent: some View {
        switch activeTab {
        case .clips:
            clipSettingsGroup()
            VStack(alignment: .leading, spacing: ui(8)) {
                Text("클립 관리")
                    .font(.subheadline.weight(.semibold))
                sceneBoardGrid
            }
        case .caption:
            VStack(alignment: .leading, spacing: ui(12)) {
                if scenes != nil { inspectorPane }
                MovieTextMarkControl(mark: $textMark)
                captionCardA
                captionCardB
                captionCardC
            }
        case .music:
            musicTabContent
        case .screen:
            screenTabContent
        case .effects:
            effectsTabContent
        }
    }

    /// 속도·색상·전환·키프레임·시간별 자막(선택한 클립)과 음성 해설(프로젝트 전체).
    private var effectsTabContent: some View { effectsTabContent(projectScope: nil) }

    /// `projectScope` nil이면 선택한 클립 효과와 음성 해설을 함께(폰·좁은 화면), true면 프로젝트 전체 음성 해설만, false면 선택한 클립 효과만 보인다.
    private func effectsTabContent(projectScope: Bool?, compactHeader: Bool = false) -> some View {
        TrailerEffectsInspector(
            sources: sources, scenes: $scenes, selectedID: $selectedSceneID, voiceovers: $voiceovers,
            segments: timelineSegments, bridge: timelineBridge, chrome: chrome, projectScope: projectScope,
            showsClipHeader: !compactHeader)
    }

    private var captionCardA: some View {
        TrailerCaptionContentLocationCard(
            captionDraft: captionDraft,
            sources: sources,
            selectedIDs: selectedSceneIDs,
            scope: $captionScope,
            scopes: CaptionApplyScope.allCases,
            screenEditor: captionScreenEditor,
            clipChoices: captionClipChoices,
            targetIDs: captionTargetBinding,
            onApply: {
                _ = applyPendingCaptionAction()
            }
        )
    }

    private var captionClipChoices: [CaptionClipChoice] {
        // 대상 클립은 왼쪽 목록의 선택을 쓴다. 자막 탭에 두 번째 클립 목록을 두지 않는다.
        return []
    }

    private var captionTargetBinding: Binding<Set<Int>>? {
        return nil
    }

    private var captionScreenEditor: AnyView? {
        guard captionScope.isScreen else { return nil }
        return AnyView(wideTitleCardEditor(isIntro: captionScope == .startScreen))
    }

    @ViewBuilder
    private var captionCardB: some View {
        if !captionScope.isScreen {
            TrailerCaptionStyleFontCard(captionDraft: captionDraft)
        }
    }

    @ViewBuilder
    private var captionCardC: some View {
        if !captionScope.isScreen {
            TrailerCaptionDetailedAdjustmentCard(captionDraft: captionDraft)
        }
    }

    private var musicTabContent: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            musicSection
            Divider()
            if let selectedSceneID,
               let scenes,
               let index = TrailerSceneEditor.index(of: selectedSceneID, in: scenes),
               let source = sources.first(where: { $0.id == scenes[index].sourceID }),
               !source.isImage {
                TrailerClipInspectorView(
                    sources: sources,
                    scenes: $scenes,
                    selectedID: $selectedSceneID,
                    aspectRatio: aspectRatio,
                    section: .audio
                )
                Divider()
            }
            musicSummarySection
        }
    }

    private var musicRightContent: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            if let selectedSceneID,
               let scenes,
               let index = TrailerSceneEditor.index(of: selectedSceneID, in: scenes),
               let source = sources.first(where: { $0.id == scenes[index].sourceID }),
               !source.isImage {
                TrailerClipInspectorView(
                    sources: sources,
                    scenes: $scenes,
                    selectedID: $selectedSceneID,
                    aspectRatio: aspectRatio,
                    section: .audio
                )
                Divider()
            }
            musicSummarySection
        }
    }

    private var musicSummarySection: some View {
        VStack(alignment: .leading, spacing: ui(6)) {
            HStack(alignment: .firstTextBaseline) {
                Text(trailerFullDurationTitle(actualTotal)).font(.ui(.title2).weight(.semibold)).monospacedDigit()
                Spacer()
                Text(sceneSummary).font(.ui(.subheadline)).foregroundStyle(.secondary)
            }
            if !photoOnly && (mode == .mediaMusic || actualTotal <= originalTotal + 0.000001) {
                Text(originalSummary).font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if let music {
                Text("음악 반복: \(musicRepeatCount)회").font(.ui(.caption)).foregroundStyle(.secondary)
            }
        }
    }

    private var screenTabContent: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            screenLeftContent
            Divider()
            screenRightContent
        }
    }

    private var screenLeftContent: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            Picker("제작 방식", selection: Binding(get: { mode }, set: onModeChange)) {
                Text("예고편").tag(VideoTrailerMode.trailer)
                Text("뮤직비디오").tag(VideoTrailerMode.mediaMusic)
            }
            .pickerStyle(.segmented)
            .disabled(isBusy)

            Divider()

            aspectSection
        }
    }

    private var screenRightContent: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            #if targetEnvironment(macCatalyst)
            DisclosureGroup("재생·클립 배치") {
                durationControls
            }
            #else
            VStack(alignment: .leading, spacing: ui(3)) {
                HStack(alignment: .firstTextBaseline) {
                    Text(trailerFullDurationTitle(actualTotal)).font(.ui(.title2).weight(.semibold)).monospacedDigit()
                    Spacer()
                    Text(sceneSummary).font(.ui(.subheadline)).foregroundStyle(.secondary)
                }
                if !photoOnly && (mode == .mediaMusic || actualTotal <= originalTotal + 0.000001) {
                    Text(originalSummary).font(.ui(.caption)).foregroundStyle(.secondary)
                }
            }

            if mode == .trailer {
                Divider()
                durationControls
            } else {
                Divider()
                clipOrderSection
            }

            TrailerClipInspectorView(
                sources: sources,
                scenes: $scenes,
                selectedID: $selectedSceneID,
                aspectRatio: aspectRatio,
                section: .framing
            )
            #endif

            if sources.isEmpty {
                Text("모든 영상이 제거되어 예고편을 만들 수 없습니다. 영상을 다시 추가해 주세요.")
                    .font(.ui(.caption)).foregroundStyle(.red)
            }
            if mode == .trailer, scenes == nil, music?.policy != .fitMusic, abs(total - baseTotal) >= 0.5 {
                Text("선택한 \(trailerFullDurationTitle(total))에 가장 가까운 길이로 맞췄어요")
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if recoveredCount > 0 {
                Text("복구됨 \(recoveredCount)개 · 멈춘 화면으로 대체된 영상").font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if skippedCount > 0 {
                Text(trailerSkippedTitle(skippedCount)).font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if excludedCount > 0 {
                Text("\(excludedCount)개 영상은 담기지 않아요. 총길이를 늘리거나 장면 길이를 줄여보세요.")
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            HStack {
                recommendationMenu
                Spacer()
                Button("이 편집 버리기", role: .destructive) { confirmingDiscard = true }
                    .font(.ui(.caption)).frame(minHeight: ui(30))
            }
            automationNoticeLine
        }
    }

    private func makeArea(size: CGSize) -> some View {
        let wide = size.width >= 640 && size.width > size.height
        let half = max(0, (size.width - 12) / 2)
        let layout = wide && !isPreviewFullscreen
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            : AnyLayout(VStackLayout(spacing: 8))
        // 넓은 화면도 같은 previewHeight와 그립을 쓴다. 기본은 반쪽 폭의 16:9, 최대는 지금 본문 높이.
        let bounds: (minimum: CGFloat, preferred: CGFloat, maximum: CGFloat) = {
            guard wide else { return previewBounds(bodyHeight: size.height, preferredFraction: 0.45) }
            let maximum = max(48, size.height - 28)
            let minimum = min(72, maximum)
            return (minimum, min(maximum, max(minimum, half * 9 / 16 + 1)), maximum)
        }()
        let previewFrameHeight: CGFloat = isPreviewFullscreen
            ? size.height
            : min(bounds.maximum, max(bounds.minimum, previewHeight ?? bounds.preferred))
        return layout {
            VStack(spacing: 0) {
                previewSection(showsOutput: true)
                    .frame(height: previewFrameHeight)
                    .frame(maxWidth: .infinity)
                if !isPreviewFullscreen {
                    previewGrip(current: previewFrameHeight, bounds: bounds)
                }
            }
            .frame(width: wide && !isPreviewFullscreen ? half : nil)
            if !isPreviewFullscreen {
                VStack(spacing: 0) {
                    ScrollView {
                        optionsSection.padding(.vertical, ui(8))
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    createBar
                }
                .frame(width: wide ? half : nil)
                .frame(maxHeight: .infinity)
            }
        }
    }

    /// 미리보기 높이 범위. 기본은 약 180pt 또는 본문의 30% 중 작은 값이라 Mac의 큰 UI 배율에서도
    /// 화면을 덮지 않는다. 그립으로는 지금 본문(키보드가 올라오면 줄어든 높이) 안에서만 조절된다.
    private func previewBounds(bodyHeight: CGFloat, preferredFraction: CGFloat = 0.3)
        -> (minimum: CGFloat, preferred: CGFloat, maximum: CGFloat) {
        let maximum = max(48, bodyHeight * 0.6)
        let minimum = min(72, maximum)
        let preferred = preferredFraction > 0.3 ? bodyHeight * preferredFraction : min(180, bodyHeight * preferredFraction)
        return (minimum, min(maximum, max(minimum, preferred)), maximum)
    }

    /// 손잡이 더블클릭: 최대 ↔ 최소를 번갈아 전환한다(드래그 범위 안).
    private func togglePreviewExtreme(current: CGFloat, bounds: (minimum: CGFloat, preferred: CGFloat, maximum: CGFloat)) {
        let atMaximum = current >= bounds.maximum - 0.5
        previewHeight = atMaximum ? bounds.minimum : bounds.maximum
    }

    private func resizablePreview(bodyHeight: CGFloat) -> some View {
        let bounds = previewBounds(bodyHeight: bodyHeight)
        let height = min(bounds.maximum, max(bounds.minimum, previewHeight ?? bounds.preferred))
        return VStack(spacing: 0) {
            previewSection(showsOutput: false)
                .frame(height: height)
                .frame(maxWidth: .infinity)
            previewGrip(current: height, bounds: bounds)
        }
    }

    /// 미리보기 아래 얇은 손잡이 하나. 글자·눈금·되돌리기 없이 끌어서만 높이를 바꾼다.
    /// `prominent`(넓은 편집 화면)는 위아래 화살표와 안내 문구로 손잡이를 눈에 띄게 한다.
    private func previewGrip(current: CGFloat, bounds: (minimum: CGFloat, preferred: CGFloat, maximum: CGFloat),
                             prominent: Bool = false) -> some View {
        Group {
            if prominent {
                HStack(spacing: 8) {
                    Capsule().fill(PorcelainMetrics.accent.opacity(0.6)).frame(width: 40, height: 5)
                    Image(systemName: "arrow.up.and.down")
                        .font(.system(size: 11, weight: .bold))
                    Text("끌어서 미리보기 크기 조절")
                        .font(.caption.weight(.medium))
                    Capsule().fill(PorcelainMetrics.accent.opacity(0.6)).frame(width: 40, height: 5)
                }
                .foregroundStyle(PorcelainMetrics.accent)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(PorcelainMetrics.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(PorcelainMetrics.accent.opacity(0.4), lineWidth: 0.5))
            } else {
                Capsule()
                    .fill(PorcelainMetrics.line)
                    .frame(width: 36, height: 4)
                    .frame(maxWidth: .infinity, minHeight: 20)
            }
        }
        .contentShape(Rectangle())
            .onTapGesture(count: 2) { togglePreviewExtreme(current: current, bounds: bounds) }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        let start = gripStartHeight ?? current
                        if gripStartHeight == nil { gripStartHeight = current }
                        previewHeight = min(bounds.maximum, max(bounds.minimum, start + value.translation.height))
                    }
                    .onEnded { _ in gripStartHeight = nil }
            )
            .accessibilityElement()
            .accessibilityLabel("미리보기 크기")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = 24
                let next = direction == .increment ? current + step : current - step
                previewHeight = min(bounds.maximum, max(bounds.minimum, next))
            }
    }

    /// 장면 선택은 적용하지 않은 자막이 있으면 먼저 묻는다.
    private var gridColumnsBinding: Binding<Int> {
        Binding(
            get: { columns },
            set: { next in
                columns = next
                hasInitializedColumns = true
            }
        )
    }

    private var guardedSelection: Binding<Int?> {
        Binding(get: { selectedSceneID }, set: { next in
            exitOutputPreview()
            guard next != selectedSceneID else { return }
            chrome.guarded {
                selectedSceneID = next
                restoreCaptionDraftFromSelectedScene()
            }
        })
    }

    @ViewBuilder
    private var sceneBoardGrid: some View {
        if let editScenes = scenes {
            TrailerStoryboardGrid(
                scenes: editScenes, sources: sources,
                selectedID: guardedSelection, selectedIDs: $selectedSceneIDs,
                columnsCount: gridColumnsBinding,
                scrollable: false,
                showToolbar: false,
                multiSelect: $isSelectingScenes,
                onSelectSceneForDetail: nil,
                onMoveScenes: { ids, position in moveScenes(ids, to: position) },
                onDuplicateScenes: { ids in duplicateScenes(ids) },
                onDeleteScenes: { ids in deleteScenes(ids) })
        } else {
            sourceOrderSection
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 폰 클립 탭 목록: Mac과 같은 TrailerClipListView(자세히/썸네일/포스터)가 남은 높이를 채우며 직접 스크롤한다.
    /// `height`가 nil이면 부모가 주는 높이를 그대로 쓴다. 직접 편집 전에는 기존 소스 순서 줄.
    @ViewBuilder
    /// `embedded`면 바깥 ScrollView 안에 놓이므로 자체 스크롤 없이 지연 내용만 그린다.
    private func phoneClipList(height: CGFloat? = nil, embedded: Bool = false) -> some View {
        if let editScenes = scenes {
            TrailerClipListView(
                scenes: editScenes, sources: sources, selectedID: selectedSceneID,
                mode: TrailerClipListMode(rawValue: clipListModeRaw) ?? .detail,
                markedIDs: isSelectingScenes ? selectedSceneIDs : nil,
                columnCount: columns,
                onSelect: { id in
                    if isSelectingScenes {
                        if selectedSceneIDs.contains(id) { selectedSceneIDs.remove(id) } else { selectedSceneIDs.insert(id) }
                    }
                    focusClip(id)
                },
                scrolls: !embedded)
                .frame(height: embedded ? nil : height)
        } else if embedded {
            sceneBoardGrid
        } else {
            ScrollView {
                sceneBoardGrid
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        }
    }

    private var backgroundPreparationKey: String {
        let sourceKey = sources.map { "\($0.id):\($0.url.path):\($0.isImage ? 1 : 0):\($0.duration)" }.joined(separator: ",")
        let sceneKey = proposal.map { "\($0.sourceID):\($0.start):\($0.length)" }.joined(separator: ",")
        return "\(sourceKey)|\(sceneKey)"
    }

    private func updateBackgroundRanking() async {
        backgroundRankGeneration += 1
        let currentGen = backgroundRankGeneration
        isRankingBackgrounds = true

        let rawCandidates = initialBackgroundCandidates
        guard !rawCandidates.isEmpty else {
            if !Task.isCancelled && backgroundRankGeneration == currentGen {
                rankedBackgroundCandidates = []
                isRankingBackgrounds = false
            }
            return
        }

        let ranked = await TrailerBackgroundRanker.rank(candidates: rawCandidates)

        guard !Task.isCancelled, backgroundRankGeneration == currentGen else { return }

        self.rankedBackgroundCandidates = ranked
        self.isRankingBackgrounds = false

        if let top1 = ranked.first {
            if introCard.isEnabled && introCard.usesFirstOrLastImage && introCard.backgroundSourceID == nil {
                var nextIntro = introCard
                nextIntro.backgroundSourceID = top1.source.id
                nextIntro.backgroundTimestamp = top1.timestamp
                introCard = nextIntro
            }
            if outroCard.isEnabled && outroCard.usesFirstOrLastImage && outroCard.backgroundSourceID == nil {
                var nextOutro = outroCard
                nextOutro.backgroundSourceID = top1.source.id
                nextOutro.backgroundTimestamp = top1.timestamp
                outroCard = nextOutro
            }
        }
    }

    private var initialBackgroundCandidates: [TrailerBackgroundCandidate] {
        let photoSources: [VideoTrailerSource]
        let activePhotoIDs = Set(proposal.filter { scene in
            sources.contains { $0.id == scene.sourceID && $0.isImage }
        }.map(\.sourceID))
        if !activePhotoIDs.isEmpty {
            photoSources = sources.filter { $0.isImage && activePhotoIDs.contains($0.id) }
        } else {
            photoSources = sources.filter(\.isImage)
        }
        let photoCandidates = photoSources.map { TrailerBackgroundCandidate(source: $0, timestamp: nil) }

        let videoClips = proposal.compactMap { scene -> (VideoTrailerSource, Double, Double)? in
            guard let src = sources.first(where: { $0.id == scene.sourceID && !$0.isImage }) else { return nil }
            return (src, scene.start, scene.length)
        }
        let effectiveClips: [(VideoTrailerSource, Double, Double)]
        if !videoClips.isEmpty {
            effectiveClips = videoClips
        } else {
            effectiveClips = sources.filter { !$0.isImage }.map { ($0, 0.0, $0.duration) }
        }

        var videoClipBuckets: [[Double]] = []
        var videoClipSources: [VideoTrailerSource] = []

        for (src, start, length) in effectiveClips {
            let maxTime = max(0.0, src.duration > 0 ? src.duration - 0.05 : 0.0)
            let rawTimes: [Double]
            if length >= 1.2 {
                rawTimes = [start + length * 0.15, start + length * 0.50, start + length * 0.85]
            } else if length >= 0.6 {
                rawTimes = [start + length * 0.30, start + length * 0.70]
            } else {
                rawTimes = [start + length * 0.50]
            }
            let clampedTimes = rawTimes.map { min(maxTime, max(0.0, $0)) }
            videoClipBuckets.append(clampedTimes)
            videoClipSources.append(src)
        }

        var stillCandidates: [TrailerBackgroundCandidate] = []
        let maxCount = videoClipBuckets.map(\.count).max() ?? 0
        for idx in 0..<maxCount {
            for (clipIdx, bucket) in videoClipBuckets.enumerated() {
                if idx < bucket.count {
                    stillCandidates.append(TrailerBackgroundCandidate(source: videoClipSources[clipIdx], timestamp: bucket[idx]))
                }
            }
        }

        return photoCandidates + stillCandidates
    }

    private func isSameTimestamp(_ lhs: Double?, _ rhs: Double?) -> Bool {
        if let lhs, let rhs {
            return abs(lhs - rhs) < 0.01
        }
        return lhs == nil && rhs == nil
    }

    private func isCandidateChosen(_ candidate: TrailerBackgroundCandidate, card: TrailerTitleCard) -> Bool {
        guard card.usesFirstOrLastImage, card.backgroundSourceID == candidate.source.id else { return false }
        return isSameTimestamp(candidate.timestamp, card.backgroundTimestamp)
    }

    /// 와이드 편집기 시작/마지막 화면: 설정 시트 없이 사용 여부·문구, 2/3/5초 단축과 정밀 조절,
    /// 단색 또는 프로젝트 사진/비디오 스틸 배경을 그 자리에서 고른다. 문구는 본편 자막 서체로 미리보기와 내보내기에 똑같이 그려진다.
    @ViewBuilder
    private func wideTitleCardEditor(isIntro: Bool) -> some View {
        let card = isIntro ? introCard : outroCard
        let binding = Binding<TrailerTitleCard>(
            get: { isIntro ? introCard : outroCard },
            set: { edited in
                // 여기서 고친 카드는 본편 자막 서체를 쓴다. 손대지 않은 카드는 기존 모양 그대로다.
                var next = edited
                next.usesBodyTypography = true
                if isIntro {
                    if introCustomBackground?.matches(card: next) == false {
                        introCustomBackground = nil
                    }
                    introCard = next
                } else {
                    if outroCustomBackground?.matches(card: next) == false {
                        outroCustomBackground = nil
                    }
                    outroCard = next
                }
            }
        )
        let name = isIntro ? "시작 화면" : "마지막 화면"
        let candidates: [TrailerBackgroundCandidate] = !rankedBackgroundCandidates.isEmpty
            ? rankedBackgroundCandidates
            : (isRankingBackgrounds ? [] : initialBackgroundCandidates.prefix(1).map { $0 })
        let customBg = isIntro ? introCustomBackground : outroCustomBackground
        let chosenCandidateImage = (customBg?.matches(card: card) == true) ? customBg?.image : nil
        let frameSource = isIntro ? firstIncludedSource : lastIncludedSource
        let background: UIImage? = card.usesFirstOrLastImage
            ? (chosenCandidateImage ?? (card.backgroundSourceID == nil ? frameSource.flatMap { sourceImages[$0.id] } : nil))
            : nil
        VStack(alignment: .leading, spacing: ui(10)) {
            Toggle("\(name) 사용", isOn: Binding(
                get: { binding.wrappedValue.isEnabled },
                set: { enabled in
                    var next = binding.wrappedValue
                    next.isEnabled = enabled
                    if enabled && next.usesFirstOrLastImage && next.backgroundSourceID == nil,
                       let top1 = rankedBackgroundCandidates.first {
                        next.backgroundSourceID = top1.source.id
                        next.backgroundTimestamp = top1.timestamp
                    }
                    binding.wrappedValue = next
                }
            ))
            .font(.subheadline.weight(.semibold))
            if card.isEnabled {
                if !isIntro {
                    MovieTravelEndingControl(card: binding, sources: proposal.compactMap { scene in
                        sources.first { $0.id == scene.sourceID }
                    })
                }
                if isIntro || card.travelEnding == nil || card.travelEnding?.isDisplayed == false {
                    TextField("제목 (예: 우리들의 제주 여행)", text: binding.title)
                        .textFieldStyle(.roundedBorder)
                    TextField("부제목 (예: 2026 가을)", text: binding.subtitle)
                        .textFieldStyle(.roundedBorder)

                    HStack(spacing: 8) {
                        Button {
                            let today = CaptionDateFormatter.single()
                            var next = binding.wrappedValue
                            if next.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                next.subtitle = today
                            } else {
                                next.subtitle += " " + today
                            }
                            binding.wrappedValue = next
                        } label: {
                            Label("오늘 날짜", systemImage: "calendar")
                                .font(.footnote.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.bordered)
                        .tint(PorcelainMetrics.accent)

                        Button {
                            let dates = sources.compactMap(\.captureDate)
                            let rangeText = CaptionDateFormatter.range(dates: dates)
                            var next = binding.wrappedValue
                            if next.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                next.subtitle = rangeText
                            } else {
                                next.subtitle += " " + rangeText
                            }
                            binding.wrappedValue = next
                        } label: {
                            Label("촬영 기간", systemImage: "clock.arrow.circlepath")
                                .font(.footnote.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.bordered)
                        .tint(PorcelainMetrics.accent)
                    }

                    TrailerTitleCardStyleControls(card: binding, bodyTypography: livePreviewTypography)
                }

                HStack {
                    Text("표시 시간").font(.footnote.weight(.semibold))
                    Spacer()
                    Text(String(format: "%.1f초", card.duration))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach([2.0, 3.0, 5.0], id: \.self) { seconds in
                        let isCurrent = abs(card.duration - seconds) < 0.05
                        Button {
                            var next = binding.wrappedValue
                            next.duration = seconds
                            binding.wrappedValue = next
                        } label: {
                            Text("\(Int(seconds))초")
                                .font(.footnote.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 28)
                        }
                        .buttonStyle(.bordered)
                        .tint(isCurrent ? PorcelainMetrics.accent : .secondary)
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
                Slider(value: binding.duration, in: 1.0...10.0, step: 0.5)
                    .accessibilityLabel("\(name) 표시 시간 정밀 조절")

                Divider()

                Text("배경 설정")
                    .font(.subheadline.weight(.semibold))

                Picker("배경", selection: Binding<Bool>(
                    get: { binding.wrappedValue.usesFirstOrLastImage },
                    set: { usesPhoto in
                        var next = binding.wrappedValue
                        next.usesFirstOrLastImage = usesPhoto
                        if usesPhoto {
                            if next.backgroundSourceID == nil, let top1 = rankedBackgroundCandidates.first {
                                next.backgroundSourceID = top1.source.id
                                next.backgroundTimestamp = top1.timestamp
                            }
                        } else {
                            next.backgroundSourceID = nil
                            next.backgroundTimestamp = nil
                        }
                        binding.wrappedValue = next
                    }
                )) {
                    Text("단색").tag(false)
                    Text("사진").tag(true)
                }
                .pickerStyle(.segmented)

                if let preview = TrailerTitleCardRenderer.renderCardImage(
                    card: card,
                    sourceImage: background,
                    renderSize: cardSheetRenderSize,
                    bodyTypography: livePreviewTypography
                ) {
                    Image(uiImage: preview)
                        .resizable()
                        .aspectRatio(cardSheetRenderSize.width / max(1.0, cardSheetRenderSize.height), contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(PorcelainMetrics.line, lineWidth: 0.5))
                        .accessibilityLabel("\(name) 미리보기")
                }

                if card.usesFirstOrLastImage {
                    let hasManual = card.backgroundSourceID != nil
                    let top1 = rankedBackgroundCandidates.first
                    let isTop1 = top1 != nil && card.backgroundSourceID == top1?.source.id && isSameTimestamp(card.backgroundTimestamp, top1?.timestamp)

                    HStack(alignment: .center, spacing: ui(8)) {
                        VStack(alignment: .leading, spacing: ui(2)) {
                            HStack(spacing: ui(6)) {
                                Text("배경 후보")
                                    .font(.subheadline.weight(.semibold))
                                if isRankingBackgrounds {
                                    ProgressView()
                                        .controlSize(.small)
                                } else if !candidates.isEmpty {
                                    Text("\(candidates.count)개")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(isTop1
                                 ? "추천 1위 장면을 배경으로 씁니다."
                                 : (hasManual
                                    ? "선택한 장면을 어둡게 깔고 문구를 올립니다."
                                    : "선택하지 않으면 \(isIntro ? "첫" : "마지막") 장면을 배경으로 씁니다."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if hasManual && !isTop1 {
                            Button("기본값으로") {
                                var next = binding.wrappedValue
                                if let top1 {
                                    next.backgroundSourceID = top1.source.id
                                    next.backgroundTimestamp = top1.timestamp
                                } else {
                                    next.backgroundSourceID = nil
                                    next.backgroundTimestamp = nil
                                }
                                binding.wrappedValue = next
                            }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(PorcelainMetrics.accent)
                            .accessibilityLabel("추천 1위 기본값으로 되돌리기")
                        }
                        Picker("보기 모드", selection: $backgroundViewModeRaw) {
                            Text("썸네일").tag("thumbnail")
                            Text("포스터").tag("poster")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        #if targetEnvironment(macCatalyst)
                        .frame(width: max(ui(148), 148))
                        #else
                        .frame(width: ui(128))
                        #endif
                    }

                    if isRankingBackgrounds && candidates.isEmpty {
                        HStack(spacing: ui(8)) {
                            ProgressView()
                            Text("배경 후보 품질 순위 분석 중...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, ui(12))
                    } else if candidates.isEmpty {
                        Text("프로젝트에 영상/사진이 없어 \(isIntro ? "첫" : "마지막") 장면을 배경으로 씁니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        let isPoster = backgroundViewModeRaw == "poster"
                        let candidateColumns = isPoster
                            ? [GridItem(.adaptive(minimum: ui(120)), spacing: ui(8))]
                            : [GridItem(.adaptive(minimum: ui(80)), spacing: ui(6))]
                        let tileHeight: CGFloat = isPoster ? ui(166) : ui(80)

                        LazyVGrid(columns: candidateColumns, spacing: isPoster ? ui(8) : ui(6)) {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                                let rank = index + 1
                                let isChosen = isCandidateChosen(candidate, card: card)
                                Button {
                                    var next = binding.wrappedValue
                                    next.usesFirstOrLastImage = true
                                    if isChosen {
                                        if let top1 = rankedBackgroundCandidates.first,
                                           candidate.source.id != top1.source.id || !isSameTimestamp(candidate.timestamp, top1.timestamp) {
                                            next.backgroundSourceID = top1.source.id
                                            next.backgroundTimestamp = top1.timestamp
                                        } else {
                                            next.backgroundSourceID = candidate.source.id
                                            next.backgroundTimestamp = candidate.timestamp
                                        }
                                    } else {
                                        next.backgroundSourceID = candidate.source.id
                                        next.backgroundTimestamp = candidate.timestamp
                                    }
                                    binding.wrappedValue = next
                                } label: {
                                    VStack(spacing: ui(3)) {
                                        ZStack(alignment: .topTrailing) {
                                            TrailerCardPhotoThumbnail(
                                                source: candidate.source,
                                                timestamp: candidate.timestamp,
                                                maxPixelSize: isPoster ? 768 : 320
                                            )
                                            .frame(maxWidth: .infinity)
                                            .frame(height: tileHeight)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .stroke(isChosen ? PorcelainMetrics.accent : PorcelainMetrics.line, lineWidth: isChosen ? 2 : 0.5)
                                            )
                                            .overlay(alignment: .topLeading) {
                                                if rank == 1 {
                                                    HStack(spacing: 2) {
                                                        Image(systemName: "hand.thumbsup.fill")
                                                            .font(.system(size: 8, weight: .bold))
                                                        Text("추천 1위")
                                                            .font(.system(size: ui(9), weight: .bold))
                                                    }
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, ui(5))
                                                    .padding(.vertical, ui(2.5))
                                                    .background(PorcelainMetrics.accent, in: Capsule())
                                                    .padding(ui(4))
                                                } else {
                                                    Text("\(rank)")
                                                        .font(.system(size: ui(10), weight: .bold))
                                                        .foregroundStyle(.white)
                                                        .padding(.horizontal, ui(5))
                                                        .padding(.vertical, ui(2))
                                                        .background(Color.black.opacity(0.65), in: Capsule())
                                                        .padding(ui(4))
                                                }
                                            }

                                            if isChosen {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 15, weight: .bold))
                                                    .foregroundStyle(PorcelainMetrics.accent)
                                                    .background(Circle().fill(Color.white).padding(1))
                                                    .padding(ui(4))
                                            }
                                        }
                                        Text(candidate.timestamp.map { videoTrailerTime($0) } ?? candidate.source.name)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    rank == 1
                                        ? "추천 1위, \(candidate.timestamp != nil ? "\(candidate.source.name) 스틸 프레임" : "\(candidate.source.name) 배경 사진")"
                                        : "\(rank)번째 추천, \(candidate.timestamp != nil ? "\(candidate.source.name) 스틸 프레임" : "\(candidate.source.name) 배경 사진")"
                                )
                                .accessibilityAddTraits(isChosen ? .isSelected : [])
                            }
                        }
                        .id(backgroundViewModeRaw)
                    }
                }
            }
        }
        .task(id: "\(isIntro)-\(card.usesFirstOrLastImage)-\(card.backgroundSourceID ?? -1)-\(card.backgroundTimestamp.map { String(format: "%.3f", $0) } ?? "nil")") {
            await loadWideCardBackground(isIntro: isIntro)
        }
    }

    /// 본편 자막의 서체(미리보기와 내보내기가 같은 규칙으로 고른다).
    private var bodyCardTypography: TrailerCaption? {
        TrailerTitleCardRenderer.bodyTypography(from: proposal.map(\.caption))
    }

    /// 미리보기 서체. Mac 통합 자막 탭에서 스타일을 고치는 중이면 아직 적용 전인 초안 서체를 바로 보여 준다.
    private var livePreviewTypography: TrailerCaption? {
        #if targetEnvironment(macCatalyst)
        if captionScope.isScreen && captionDraft.isDirty { return captionDraft.styleSample }
        #endif
        return bodyCardTypography
    }

    /// 고른 프로젝트 사진/스틸과 첫/마지막 장면 프레임을 미리 읽어 둔다. 사진/스틸을 읽지 못하면 장면 프레임이 대신 쓰인다.
    private func loadWideCardBackground(isIntro: Bool) async {
        await loadCardSheetMedia(isIntro ? .intro : .outro)
        let card = isIntro ? introCard : outroCard
        guard card.usesFirstOrLastImage, let id = card.backgroundSourceID,
              let src = sources.first(where: { $0.id == id }) else {
            if isIntro { introCustomBackground = nil } else { outroCustomBackground = nil }
            return
        }
        let ts = card.backgroundTimestamp
        let time = ts ?? 0.0
        let clampedTime = max(0.0, src.duration > 0 ? min(time, src.duration - 0.05) : 0.0)
        let image = try? await VideoTrailerModel.extractStillImage(source: src, at: src.isImage ? 0 : clampedTime, maxPixelSize: 1920)
        if !Task.isCancelled {
            let currentCard = isIntro ? introCard : outroCard
            guard currentCard.usesFirstOrLastImage, currentCard.backgroundSourceID == id,
                  isSameTimestamp(currentCard.backgroundTimestamp, ts) else { return }
            if let image {
                let custom = TrailerCustomCardBackground(sourceID: id, timestamp: ts, image: image)
                if isIntro { introCustomBackground = custom } else { outroCustomBackground = custom }
            } else {
                if isIntro { introCustomBackground = nil } else { outroCustomBackground = nil }
            }
        }
    }

    private func moveScenes(_ ids: Set<Int>, to position: Int) {
        guard var next = scenes else { return }
        TrailerSceneEditor.moveScenes(ids: ids, toOneBasedPosition: position, in: &next)
        scenes = next
        appliedOrder = nil
    }

    private func duplicateScenes(_ ids: Set<Int>) {
        guard var next = scenes else { return }
        var nextID = nextSceneID
        let added = TrailerSceneEditor.duplicateScenes(ids: ids, in: &next, nextID: &nextID)
        scenes = next
        nextSceneID = nextID
        if let first = added.first { guardedSelection.wrappedValue = first }
        selectedSceneIDs = Set(added)
    }

    private func deleteScenes(_ ids: Set<Int>) {
        chrome.guarded {
            guard var next = scenes else { return }
            let firstIndex = next.firstIndex { ids.contains($0.id) } ?? 0
            TrailerSceneEditor.deleteScenes(ids: ids, in: &next)
            scenes = next
            let remaining = Set(next.map(\.id))
            selectedSceneIDs = selectedSceneIDs.intersection(remaining)
            if let current = selectedSceneID, !remaining.contains(current) {
                selectedSceneID = next.isEmpty ? nil : next[min(firstIndex, next.count - 1)].id
            }
        }
    }

    /// 선택 중이면 고른 장면들, 아니면 현재 선택 장면 하나.
    private var effectiveSceneIDs: Set<Int> {
        if !selectedSceneIDs.isEmpty { return selectedSceneIDs }
        if let selectedSceneID { return [selectedSceneID] }
        return []
    }

    private func outlinedAction(_ title: String, tint: Color = PorcelainMetrics.accent,
                                enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(tint, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    /// 클립 탭의 압축 설정 묶음: 정보 줄 + 동일 모양 버튼 한 줄 + (단일 선택일 때) 타이밍.
    @ViewBuilder
    private func clipSettingsGroup(showsInspector: Bool = true, compact: Bool = false) -> some View {
        if let editScenes = scenes {
            let ids = effectiveSceneIDs
            let currentIndex = TrailerSceneEditor.index(of: selectedSceneID, in: editScenes)
            VStack(alignment: .leading, spacing: 8) {
                if compact {
                    // 폰: 개수/선택 표시와 … 메뉴 한 줄. 복사·이동·삭제와 드문 동작은 메뉴에 둔다.
                    HStack(spacing: 8) {
                        Text(isSelectingScenes
                             ? "\(selectedSceneIDs.count)개 선택"
                             : "\((currentIndex ?? -1) + 1)/\(editScenes.count)")
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                        Spacer(minLength: 4)
                        Button(isSelectingScenes ? "완료" : "선택") { toggleSceneSelecting() }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PorcelainMetrics.accent)
                            .frame(minHeight: 44)
                        Menu {
                            Menu("한 줄 \(columns)개") {
                                ForEach(2...6, id: \.self) { count in
                                    Button("\(count)개") { gridColumnsBinding.wrappedValue = count }
                                }
                            }
                            if isSelectingScenes {
                                Button("전체선택") { selectedSceneIDs = Set(editScenes.map(\.id)) }
                                Button("해제") { selectedSceneIDs.removeAll() }
                            }
                            Divider()
                            Button { duplicateScenes(ids) } label: { Label("복사", systemImage: "plus.square.on.square") }
                                .disabled(ids.isEmpty)
                            Button {
                                let first = editScenes.firstIndex { ids.contains($0.id) } ?? 0
                                sceneMoveTarget = "\(first + 1)"
                                showingSceneMoveSheet = true
                            } label: { Label("이동", systemImage: "arrow.up.and.down.and.arrow.left.and.right") }
                                .disabled(ids.isEmpty)
                            Button(role: .destructive) { deleteScenes(ids) } label: { Label("삭제", systemImage: "trash") }
                                .disabled(ids.isEmpty)
                            Divider()
                            recommendationMenuItems
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.system(size: 22))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("클립 관리 더보기")
                    }
                } else {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(2...6, id: \.self) { count in
                            Button("\(count)개") { gridColumnsBinding.wrappedValue = count }
                        }
                    } label: {
                        Text("한 줄 \(columns)개")
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                    }
                    Text(isSelectingScenes
                         ? "\(selectedSceneIDs.count)개 선택"
                         : "\((currentIndex ?? -1) + 1)/\(editScenes.count)")
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                    Spacer(minLength: 4)
                    if isSelectingScenes {
                        Button("전체선택") { selectedSceneIDs = Set(editScenes.map(\.id)) }
                            .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                        Button("해제") { selectedSceneIDs.removeAll() }
                            .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                    }
                }
                automationControls(ids: ids, scenes: editScenes)
                }
                if compact { automationNoticeLine }
                if showsInspector, !isSelectingScenes {
                    inspectorPane
                }
            }
            .sheet(isPresented: $showingSceneMoveSheet) {
                sceneMoveSheet(count: ids.count, total: editScenes.count)
            }
        }
    }

    /// 다중 선택 모드를 켜고 끈다(켤 때 현재 장면을 선택에 넣고, 끌 때 현재 장면 하나만 남긴다).
    private func toggleSceneSelecting() {
        if isSelectingScenes {
            isSelectingScenes = false
            selectedSceneIDs = selectedSceneID.map { [$0] } ?? []
        } else {
            isSelectingScenes = true
            if let selectedSceneID { selectedSceneIDs.insert(selectedSceneID) }
        }
    }

    private func sceneMoveSheet(count: Int, total: Int) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("선택한 \(count)개 장면을 이동할 1기준 위치 번호를 입력하세요.")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Text("목표 위치:").font(.headline)
                    TextField("1 ~ \(total)", text: $sceneMoveTarget)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                    Text("번째 (1 ~ \(total))").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            .navigationTitle("장면 위치 이동")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { showingSceneMoveSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("이동") {
                        if let target = Int(sceneMoveTarget.trimmingCharacters(in: .whitespacesAndNewlines)), target >= 1 {
                            moveScenes(effectiveSceneIDs, to: target)
                        }
                        showingSceneMoveSheet = false
                    }
                    .fontWeight(.bold)
                }
            }
        }
        .presentationDetents([.fraction(0.35), .medium])
    }

    @ViewBuilder
    private func boardPane(columns: Int) -> some View {
        sceneBoardGrid
    }

    private var inspectorPane: some View {
        VStack(alignment: .leading) {
            if let selectedSceneID, let scene = scenes?.first(where: { $0.id == selectedSceneID }),
               let source = sources.first(where: { $0.id == scene.sourceID }), let id = source.livePhotoID {
                TrailerLivePhotoControl(assetID: id, source: source, sources: $sources, scenes: $scenes)
                    .id(scene.id)
            }
            TrailerClipInspectorView(sources: sources, scenes: $scenes, selectedID: $selectedSceneID,
                                     aspectRatio: aspectRatio, section: .timing, baselines: $timingBaselines)
        }
    }

    private var activePreviewContext: (source: VideoTrailerSource?, duration: Double, framing: VideoTrailerImageClip.Framing?,
                                       caption: TrailerCaption?) {
        if let selectedSceneID,
           let editScenes = scenes,
           let selectedScene = editScenes.first(where: { $0.id == selectedSceneID }),
           let source = sources.first(where: { $0.id == selectedScene.sourceID }) {
            let framing: VideoTrailerImageClip.Framing? = (selectedScene.fitsFrame || selectedScene.offsetX != 0 || selectedScene.offsetY != 0)
                ? .init(fitsFrame: selectedScene.fitsFrame, offsetX: selectedScene.offsetX, offsetY: selectedScene.offsetY)
                : nil
            // 내보내기(`TrailerPreparedPlan.manual`)와 같은 규칙: 빈 문구는 그리지 않는다.
            let candidateCaption = (captionDraft.sceneID == selectedScene.id) ? captionDraft.caption : selectedScene.caption
            let caption = candidateCaption.flatMap {
                $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
            }
            return (source, selectedScene.length, framing, caption)
        }
        guard let first = sources.first else {
            return (nil, 3.0, nil, nil)
        }
        if let planned = proposal.first(where: { $0.sourceID == first.id }) {
            let framing: VideoTrailerImageClip.Framing? = (planned.fitsFrame || planned.offsetX != 0 || planned.offsetY != 0)
                ? .init(fitsFrame: planned.fitsFrame, offsetX: planned.offsetX, offsetY: planned.offsetY)
                : nil
            return (first, planned.length, framing, planned.caption)
        }
        return (first, VideoTrailerBatchPlan.sceneLength(first, clipLength: clipLength), nil, nil)
    }

    /// 렌더 중에는 렌더가 시작 때 고정한 장면을 진행 순서대로 소리 없는 정지 화면으로 보여 준다.
    private var renderStillContext: (source: VideoTrailerSource, duration: Double, caption: TrailerCaption?, time: Double?)? {
        guard isBusy, !renderPlan.isEmpty else { return nil }
        let index = min(renderPlan.count - 1, max(0, joinProgress?.completed ?? 0))
        let scene = renderPlan[index]
        guard let source = sources.first(where: { $0.id == scene.sourceID }) else { return nil }
        return (source, scene.length, scene.caption, source.isImage ? nil : scene.start)
    }

    /// `showsOutput`이면(영상 만들기 영역) 지금 편집으로 만든 완성 영상만 플레이어로 보여 준다.
    /// 지난 편집의 영상이나 렌더 중의 이전 영상은 보이지 않는다.
    private func previewSection(showsOutput: Bool, hugsPicture: Bool = false, showsPlayOverlay: Bool = true) -> some View {
        let context = activePreviewContext
        let still = renderStillContext
        let rendering = still != nil
        let activeOutputURL = showsOutput && isOutputCurrent && !rendering ? outputURL : nil
        let retainedModel = activeOutputURL.map { outputPlaybackOwner.model(for: $0, name: outputName) }
        return TrailerWorkspacePreview(
            outputURL: activeOutputURL,
            retainedModel: retainedModel,
            firstSource: still?.source ?? context.source,
            firstVideo: sources.first { !$0.isImage },
            aspectRatio: aspectRatio,
            isBusy: isBusy,
            status: status,
            error: error,
            exportProgress: exportProgress,
            joinProgress: joinProgress,
            accessoryControls: AnyView(trailerControlsView),
            // In fullscreen the close button and Escape return to the editor, not leave it.
            onClose: isPreviewFullscreen ? { setFullscreen(false) } : onClose,
            isFullscreen: isPreviewFullscreen,
            onCancel: chrome.onCancelWork,
            onRetry: chrome.onRetryRender,
            previewSceneDuration: still?.duration ?? context.duration,
            previewFraming: still == nil ? context.framing : nil,
            previewCaption: still.map { $0.caption } ?? context.caption,
            outputName: outputName,
            pauseRequest: pauseRequest,
            stillTime: still?.time,
            timelineBridge: timelineBridge,
            draftPreview: showsOutput && isOutputCurrent ? nil : draftPreviewInput,
            hugsPicture: hugsPicture
        )
        .overlay(alignment: .topLeading) {
            if showsPlayOverlay && activeOutputURL == nil {
                TrailerPreviewPlayPauseButton(bridge: timelineBridge)
                    .padding(8)
            }
        }
    }

    /// 플레이어 안의 전체 화면 버튼. 저장은 아래 고정 줄의 주 행동 하나뿐이다.
    private var trailerControlsView: some View {
        Button { setFullscreen(!isPreviewFullscreen) } label: {
            SharedPlayerCircleLabel(systemImage: isPreviewFullscreen
                ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        }
        .accessibilityLabel(isPreviewFullscreen ? "전체화면 닫기" : "전체화면")
    }

    /// Highlighted only while the list still is exactly what that choice produced (or, for
    /// 촬영순/추가순, still matches that deterministic order), so a manual drag or scene move clears it.
    private func isOrderSelected(_ choice: TrailerOrderChoice) -> Bool {
        let ids = sources.map(\.id)
        if let editScenes = scenes {
            let reorderedIDs = TrailerSceneEditor.reorderScenesBySourceOrder(scenes: editScenes, sourceIDs: ids).map(\.id)
            if reorderedIDs != editScenes.map(\.id) {
                return false
            }
        }
        if let appliedOrder {
            return appliedOrder.choice == choice && appliedOrder.ids == ids
        }
        let chronologicalIDs = VideoTrailerSourceOrder.chronological(sources).map(\.id)
        if ids == chronologicalIDs {
            return choice == .chronological
        }
        let addedIDs = VideoTrailerSourceOrder.added(sources).map(\.id)
        if ids == addedIDs {
            return choice == .added
        }
        return false
    }

    private func orderButton(_ title: String, _ choice: TrailerOrderChoice,
                             _ arrange: @escaping ([VideoTrailerSource]) -> [VideoTrailerSource]) -> some View {
        TrailerChoiceButton(title: title, selected: isOrderSelected(choice), height: 28) {
            revealedSourceID = nil
            let next = arrange(sources)
            let nextIDs = next.map(\.id)
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) {
                sources = next
                if let editScenes = scenes {
                    scenes = TrailerSceneEditor.reorderScenesBySourceOrder(scenes: editScenes, sourceIDs: nextIDs)
                }
            }
            appliedOrder = (choice, nextIDs)
        }
        .frame(maxWidth: .infinity, minHeight: ui(28))
    }

    private var clipOrderButtons: some View {
        HStack(spacing: ui(4)) {
            orderButton("촬영순", .chronological) { VideoTrailerSourceOrder.chronological($0) }
            orderButton("추가순", .added) { VideoTrailerSourceOrder.added($0) }
            // Shuffled once, here, on the explicit tap; never again on a redraw.
            orderButton("랜덤", .random) { VideoTrailerSourceOrder.randomized($0) }
        }
    }

    private var clipOrderSection: some View {
        VStack(alignment: .leading, spacing: ui(6)) {
            HStack(spacing: ui(6)) {
                Text("클립 순서")
                    .font(.ui(.subheadline).weight(.semibold))
                Spacer()
            }
            clipOrderButtons
        }
    }

    /// 고정 머리글: 프로젝트 이름, 되돌리기/다시 실행, 편집본 저장 버튼 하나(저장/저장 중…/저장됨/저장 실패),
    /// 그리고 편집 · 영상 만들기 두 영역 전환.
    private func projectBar(showsPaneSelector: Bool) -> some View {
        HStack(spacing: ui(4)) {
            #if targetEnvironment(macCatalyst)
            if showsPaneSelector {
                // 클립/미리보기/설정은 같은 폭으로 나뉘고, 좁아지면 프로젝트 이름이 먼저 줄어든다.
                Picker("편집 창", selection: $macLayoutRaw) {
                    ForEach(MacEditorLayout.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .frame(minWidth: 210, idealWidth: 300, maxWidth: 360)
                .layoutPriority(1)
            }
            #endif
            Spacer(minLength: ui(4))
            // Mac은 타임라인 옆의 되돌리기·다시 실행 한 쌍만 둔다(머리글에 같은 단추를 겹쳐 두지 않는다).
            #if targetEnvironment(macCatalyst)
            let saved = isSaved && isOutputCurrent
            if !(previewingOutput && isOutputCurrent && outputURL != nil) {
                Button {
                    if saved { chrome.onOpenSavedLocation() }
                    else if applyPendingCaptionAction() { chrome.onSaveAndExport() }
                } label: {
                    Label(saved ? "폰하드에서 보기" : "저장",
                          systemImage: saved ? "folder" : "tray.and.arrow.down")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .help(saved ? "저장한 파일을 폰하드에서 보기" : "완성 영상을 폰하드에 저장")
                .accessibilityHint(saved ? "저장한 폴더로 이동합니다." : "완성 영상을 폰하드에 저장합니다.")
                .disabled(exportBlocked || isBusy || inspectorTimeTarget != nil)
            }
            #else
            Button(action: chrome.onUndo) {
                InterfaceIcon(systemName: "arrow.uturn.backward", size: 24)
                    .frame(minWidth: ui(44), minHeight: ui(44)).contentShape(Rectangle())
            }
            .disabled(!chrome.canUndo).accessibilityLabel("되돌리기")
            Button(action: chrome.onRedo) {
                InterfaceIcon(systemName: "arrow.uturn.forward", size: 24)
                    .frame(minWidth: ui(44), minHeight: ui(44)).contentShape(Rectangle())
            }
            .disabled(!chrome.canRedo).accessibilityLabel("다시 실행")
            #endif
        }
        .buttonStyle(.plain)
    }

    private var sourceOrderSection: some View {
        VStack(alignment: .leading, spacing: ui(6)) {
            HStack(spacing: ui(6)) {
                Text("클립 순서 (\(sources.count))")
                    .font(.ui(.subheadline).weight(.semibold))
                Spacer()
            }

            clipOrderButtons

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: ui(8)) {
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                        sourceCell(index: index, source: source)
                            .frame(width: ui(64), height: ui(64))
                    }
                }
                .padding(.vertical, ui(2))
            }
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            Picker("제작 방식", selection: Binding(get: { mode }, set: onModeChange)) {
                Text("예고편").tag(VideoTrailerMode.trailer)
                Text("뮤직비디오").tag(VideoTrailerMode.mediaMusic)
            }
            .pickerStyle(.segmented)
            .disabled(isBusy)

            musicSection

            Divider()

            VStack(alignment: .leading, spacing: ui(3)) {
                HStack(alignment: .firstTextBaseline) {
                    Text(trailerFullDurationTitle(actualTotal)).font(.ui(.title2).weight(.semibold)).monospacedDigit()
                    Spacer()
                    Text(sceneSummary).font(.ui(.subheadline)).foregroundStyle(.secondary)
                }
                if !photoOnly && (mode == .mediaMusic || actualTotal <= originalTotal + 0.000001) {
                    Text(originalSummary).font(.ui(.caption)).foregroundStyle(.secondary)
                }
            }

            if mode == .trailer {
                Divider()
                durationControls
            } else {
                Divider()
                clipOrderSection
            }

            Divider()

            aspectSection

            if sources.isEmpty {
                Text("모든 영상이 제거되어 예고편을 만들 수 없습니다. 영상을 다시 추가해 주세요.")
                    .font(.ui(.caption)).foregroundStyle(.red)
            }
            if mode == .trailer, scenes == nil, music?.policy != .fitMusic, abs(total - baseTotal) >= 0.5 {
                Text("선택한 \(trailerFullDurationTitle(total))에 가장 가까운 길이로 맞췄어요")
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if recoveredCount > 0 {
                Text("복구됨 \(recoveredCount)개 · 멈춘 화면으로 대체된 영상").font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if skippedCount > 0 {
                Text(trailerSkippedTitle(skippedCount)).font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if excludedCount > 0 {
                Text("\(excludedCount)개 영상은 담기지 않아요. 총길이를 늘리거나 장면 길이를 줄여보세요.")
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            HStack {
                recommendationMenu
                Spacer()
                Button("이 편집 버리기", role: .destructive) { confirmingDiscard = true }
                    .font(.ui(.caption)).frame(minHeight: ui(30))
            }
            automationNoticeLine
        }
    }

    /// 위쪽 제목은 지금 편집 중인 프로젝트 이름이다(이름이 비어 있을 때만 기본 문구).
    private var settingsTitle: String { chrome.title.isEmpty ? "영상 편집" : chrome.title }

    private func musicPolicyTitle(_ policy: TrailerMusicPolicy) -> String {
        guard policy == .fitMusic, let music, music.policy == .fitMusic else { return policy.title }
        return TrailerMusicPolicy.fitTitle(count: music.fitCount)
    }

    /// Tapping "음악 길이에 맞추기" while it is already chosen fits one more run of the
    /// music; arriving from any other policy starts again at one.
    private func chooseMusicPolicy(_ policy: TrailerMusicPolicy) {
        guard var selection = music else { return }
        let previousMusic = music, previousTotal = total
        if policy == .fitMusic, selection.policy == .fitMusic {
            selection.fitCount = min(TrailerMusic.maximumRepeats, selection.fitCount + 1)
        } else {
            selection.fitCount = 1
        }
        selection.policy = policy
        music = selection
        syncTotalToFit(selection)
        // 고른 횟수의 길이에 한 장면도 통째로 안 들어가면 이전 선택을 그대로 둔다(장면은 바뀌지 않았다).
        if !fitManualScenesToMusic() {
            music = previousMusic
            total = previousTotal
        } else if policy == .fitMusic {
            budgetTarget = nil   // 이제 음악 길이 × 횟수가 예산이다.
        }
    }

    /// 정한 전체 길이(음악 길이 맞춤이 아닐 때)를 카드·클립 길이 변경 뒤에도 지킨다. capOnly는 클립 길이 변경(채우려고 늘리지 않음).
    private func refitToBudgetTarget(capOnly: Bool) {
        guard mode == .trailer, let target = budgetTarget, music?.policy != .fitMusic, var next = scenes else { return }
        guard TrailerSceneEditor.fitScenesToBudget(scenes: &next, sources: sources, bodyTarget: target - cardsDuration,
                                                   capOnly: capOnly || clipChoiceExplicit,
                                                   outroLength: outroCard.isEnabled ? outroCard.duration : 0) != nil else {
            let shortest = TrailerSceneEditor.budgetBodyBounds(scenes: next, sources: sources).minimum + cardsDuration
            budgetNotice = "가장 짧은 장면도 동작이 잘리지 않으려면 전체 \(videoTrailerTime(shortest)) 이상이 필요해요."
            return
        }
        if next != scenes { scenes = next }
        total = TrailerSceneEditor.outputBodyDuration(next, outroLength: outroCard.isEnabled ? outroCard.duration : 0)
    }

    /// 직접 편집한 장면은 컷·순서·자막·시작 위치를 그대로 두고 길이만 (음악 길이 × 고른 반복 − 시작/마지막 화면)에 맞춰 다시 나눈다.
    /// 반복 횟수는 늘리지 않는다. 보호된 동작은 자르지 않고, 다 안 들어가면 덜 중요한 장면을 통째로 빼며 그렇게 알린다.
    /// 한 장면도 안 들어가면 장면을 그대로 두고 false.
    @discardableResult
    private func fitManualScenesToMusic() -> Bool {
        guard mode == .trailer, let selection0 = music, selection0.policy == .fitMusic, selection0.duration > 0 else {
            musicFitNotice = nil
            return true
        }
        materializeSceneEditsIfNeeded()
        guard var next = scenes, let selection = music else { musicFitNotice = nil; return true }
        let result = TrailerSceneEditor.fitScenesToMusic(scenes: &next, sources: sources, musicDuration: selection.duration,
                                                         startCount: selection.fitCount, cardsDuration: cardsDuration,
                                                         maximumRepeats: TrailerMusic.maximumRepeats, capOnly: clipChoiceExplicit,
                                                         outroLength: outroCard.isEnabled ? outroCard.duration : 0)
        if next != scenes! { scenes = next }
        syncTotalToFit(music)
        let actualWhole = result.total + cardsDuration
        if !result.fits {
            // 목표가 아무리 짧아도 동작 구간을 피크 중심으로 좁혀 담으므로, 맞출 수 없는 경우는 포함된 장면이 하나도 없을 때뿐이다.
            musicFitNotice = "음악 \(selection.fitCount)회(\(videoTrailerTime(selection.fittedDuration)))에 맞출 포함된 장면이 없어요. 이전 설정을 그대로 둡니다."
        } else if TrailerSceneEditor.keepsManualScenesAsIs(next), actualWhole > selection.fittedDuration + 0.05 {
            // 직접 시간을 정했거나 더 줄일 수 없는 직접 편집 클립이 음악 길이보다 길다: 그 길이를 지키고 영상 전체를 실제 길이로 만든다. 음악은 영상 끝까지 이어서 재생한다.
            musicFitNotice = "직접 편집한 클립을 그대로 지키려고 영상은 \(videoTrailerTime(actualWhole))로 만들어요(음악 \(selection.fitCount)회 \(videoTrailerTime(selection.fittedDuration))보다 김). 음악은 영상 끝까지 이어서 재생돼요." + (result.excluded > 0 ? " 직접 편집하지 않은 클립 \(result.excluded)개는 길이 맞춤으로 뺐어요." : "")
        } else if TrailerSceneEditor.keepsManualScenesAsIs(next), actualWhole < selection.fittedDuration - 0.05 {
            // 직접 편집한 목록이 곧 결과라 반복하지 않는다: 영상은 이 실제 길이이고 영상이 끝나면 음악도 멈춘다.
            musicFitNotice = "직접 편집한 클립은 반복하지 않고 그대로 만들어 영상은 \(videoTrailerTime(actualWhole))예요(음악 \(selection.fitCount)회 \(videoTrailerTime(selection.fittedDuration))보다 짧음). 영상이 끝나면 음악도 멈춰요." + (result.excluded > 0 ? " 직접 편집하지 않은 클립 \(result.excluded)개는 길이 맞춤으로 뺐어요." : "")
        } else if result.excluded > 0 {
            musicFitNotice = "전체 \(videoTrailerTime(result.total + cardsDuration))에 맞추려고 덜 중요한 장면 \(result.excluded)개를 통째로 뺐어요. 길이를 늘리면 다시 들어갑니다."
        } else {
            musicFitNotice = nil
        }
        return result.fits
    }

    /// 고른 클립만 음악 길이에 다시 맞춘다. 고르지 않은 클립은 길이·제외·보호가 그대로다.
    private func fitSelectedScenesToMusic(_ ids: Set<Int>) {
        guard mode == .trailer, let selection = music, selection.policy == .fitMusic, selection.duration > 0,
              var next = scenes else { return }
        TrailerSceneEditor.freezing(except: ids, in: &next) { list in
            _ = TrailerSceneEditor.fitScenesToMusic(scenes: &list, sources: sources, musicDuration: selection.duration,
                                                    startCount: selection.fitCount, cardsDuration: cardsDuration,
                                                    maximumRepeats: TrailerMusic.maximumRepeats, capOnly: clipChoiceExplicit,
                                                    outroLength: outroCard.isEnabled ? outroCard.duration : 0)
        }
        if next != scenes { scenes = next }
        syncTotalToFit(music)
    }

    /// 정한 전체 길이(음악 길이 맞춤이 아닐 때)를 고른 클립 안에서만 지킨다. 고르지 않은 클립은 그대로다.
    private func fitSelectedScenesToBudget(_ ids: Set<Int>) {
        guard mode == .trailer, let target = budgetTarget, music?.policy != .fitMusic, var next = scenes else { return }
        TrailerSceneEditor.freezing(except: ids, in: &next) { list in
            _ = TrailerSceneEditor.fitScenesToBudget(scenes: &list, sources: sources, bodyTarget: target - cardsDuration, capOnly: true,
                                                   outroLength: outroCard.isEnabled ? outroCard.duration : 0)
        }
        if next != scenes { scenes = next }
    }

    /// 편집 뒤 실제 본편 길이를 전체 길이 값에 반영한다. 음악 길이 맞춤이면 보호 장면이 이기는 실제 길이를 쓴다.
    private func syncTotalToIncludedScenes() {
        guard let editScenes = scenes else { return }
        total = TrailerSceneEditor.outputBodyDuration(editScenes, outroLength: outroCard.isEnabled ? outroCard.duration : 0)
        syncTotalToFit(music)
    }

    // MARK: 선택 추천

    /// 미리보기·내보내기가 쓰는 계획과 같은 값으로 말하는 실제 결과 한 줄(길이 맞춤을 마친 뒤의 영상 길이, 장면 수, 음악 길이 맞춤이면 음악 길이).
    private var actualResultLine: String {
        var text = "실제 영상 \(videoTrailerTime(actualTotal)) · 장면 \(proposal.count)개"
        if let music, music.policy == .fitMusic { text += " · 음악 \(music.fitCount)회 \(videoTrailerTime(music.fittedDuration))" }
        return text
    }

    /// 고른 클립(또는 모든 클립)에 현재 자동 추천을 적용하고 길이·음악 맞춤까지 마무리한다. 순서는 바꾸지 않고, 고정한 클립과 고르지 않은 클립은 건드리지 않는다.
    /// 추천이 바꿀 값이 없거나(이미 같음) 고른 클립의 시간이 모두 고정이어도 거절하지 않는다: 값은 그대로 두고 고른 클립 안에서 허용된 자동 필드만
    /// 길이·음악 맞춤으로 정리해 실제 결과를 알린다. 잠금 해제를 요구하지 않는다. 포함된 클립이 하나도 없을 때만 거절한다.
    /// 장면 목록을 버리지 않으므로 직접 편집한 클립의 자막·소리·프레이밍·제외·순서가 모두 남고 되돌리기 한 단계로 되돌아간다.
    private func recommendAutomatically(allUnprotected: Bool) {
        chrome.guarded {
            guard !legacyAnalysisPending else {
                automationNotice = "소리 분석이 끝난 뒤에 추천을 적용할 수 있어요."
                return
            }
            guard var next = scenes else { return }
            // 대상은 지금 정해 두고 끝까지 그 클립만 다룬다. 전체 적용은 사용자가 뺀 클립을 제외한 모든 클립(예산이 뺀 클립 포함)이다.
            let ids = allUnprotected ? Set(next.filter { !$0.excluded || $0.budgetExcluded }.map(\.id)) : effectiveSceneIDs
            guard !ids.isEmpty else {
                automationNotice = allUnprotected ? "추천을 적용할 클립이 없어요." : "추천을 적용할 클립을 먼저 고르세요."
                return
            }
            let counts = TrailerSceneEditor.automationCounts(ids: ids, in: next)
            guard counts.eligible + counts.protected > 0 || next.contains(where: { ids.contains($0.id) && $0.budgetExcluded }) else {
                automationNotice = "고른 클립이 모두 제외돼 있어 추천을 적용할 수 없어요."
                return
            }
            let changed = TrailerSceneEditor.refreshAutomaticScenes(ids: ids, sources: sources, clipLength: clipLength, in: &next)
            if next != scenes { scenes = next }
            // 길이 맞춤도 고른 클립 안에서만 움직인다(고르지 않은 클립은 그대로). 추천이 바뀐 게 없어도 같은 맞춤을 끝까지 한다.
            fitSelectedScenesToMusic(ids)
            fitSelectedScenesToBudget(ids)
            syncTotalToIncludedScenes()
            if changed > 0 { appliedOrder = nil }
            if changed > 0 {
                automationNotice = "추천을 \(changed)개 클립에 적용하고 길이를 맞췄어요. \(actualResultLine). 순서와 자막·소리·프레이밍은 그대로예요."
            } else if counts.eligible > 0 {
                automationNotice = "추천 가능한 \(counts.eligible)개는 이미 추천과 같아 값은 그대로 두고 길이 맞춤을 마무리했어요. \(actualResultLine)."
            } else {
                automationNotice = "선택한 클립의 추천을 마쳤어요. \(actualResultLine)."
            }
        }
    }

    // MARK: 타임라인 편집 줄 (다듬기 · 나누기 · 이동)

    /// 선택한 포함 클립 안의 재생 위치(장면 안 초). 선택한 클립 밖이거나 경계에 너무 가까워 나눌 수 없으면 nil이다.
    private var splitLocalTime: Double? {
        guard let editScenes = scenes, let id = selectedSceneID,
              let scene = editScenes.first(where: { $0.id == id }), !scene.excluded else { return nil }
        let segments = timelineSegments
        let playhead = TrailerTimelineGeometry.playheadSeconds(
            currentSeconds: timelineBridge.currentSeconds, durationSeconds: timelineBridge.durationSeconds,
            hasPlayer: timelineBridge.hasPlayer, segments: segments)
        guard let local = TrailerTimelineGeometry.localTime(ofScene: id, atSeconds: playhead, segments: segments),
              TrailerSceneEditor.canSplit(id, atLocalTime: local, source: sources.first { $0.id == scene.sourceID }, in: editScenes) else { return nil }
        return local
    }

    private var splitDisabledHint: String {
        if scenes == nil || selectedSceneID == nil { return "나눌 클립을 먼저 고르세요." }
        if !timelineBridge.hasPlayer { return "미리보기 재생 위치가 있어야 나눌 수 있어요." }
        return "재생 위치를 선택한 클립 안쪽(양 끝에서 조금 떨어진 곳)에 두면 나눌 수 있어요."
    }

    private func splitSelectedAtPlayhead() {
        chrome.guarded {
            guard let local = splitLocalTime, let id = selectedSceneID, var next = scenes,
                  let scene = next.first(where: { $0.id == id }) else {
                automationNotice = splitDisabledHint
                return
            }
            var nextID = nextSceneID
            let source = sources.first { $0.id == scene.sourceID }
            guard TrailerSceneEditor.split(id, atLocalTime: local, source: source, in: &next, nextID: &nextID) != nil else {
                automationNotice = splitDisabledHint
                return
            }
            scenes = next
            nextSceneID = nextID
            // 총 길이는 그대로이고 두 조각 모두 잠긴다. 재생 상태는 건드리지 않는다.
            automationNotice = String(format: "재생 위치에서 둘로 나눴어요 (앞 %.1f초 · 뒤 %.1f초).", local / TrailerSceneEditor.outputRate(scene), (scene.length - local) / TrailerSceneEditor.outputRate(scene))
        }
    }

    private func trimScene(_ id: Int, edge: TrailerSceneEditor.TrimEdge, by delta: Double) {
        chrome.guarded {
            guard var next = scenes, let scene = next.first(where: { $0.id == id }),
                  let source = sources.first(where: { $0.id == scene.sourceID }),
                  let window = TrailerSceneEditor.trimCandidate(scene, edge: edge, by: delta, source: source) else { return }
            guard TrailerSceneEditor.trim(id, start: window.start, length: window.length, source: source, in: &next) else {
                automationNotice = "원본 범위 안에서 더 다듬을 수 없어요."
                return
            }
            scenes = next
            syncTotalToIncludedScenes()
            automationNotice = String(format: "클립 길이를 %.1f초로 다듬었어요.", window.length / TrailerSceneEditor.outputRate(scene))
        }
    }

    private func moveSceneStep(_ id: Int, _ step: Int) {
        chrome.guarded {
            guard var next = scenes, TrailerSceneEditor.moveIncluded(id, step: step, in: &next) else { return }
            scenes = next
            appliedOrder = nil
        }
    }

    /// 클립 관리 옆 자동 추천 줄. 선택 상태와 잠금 개수, 마지막 결과를 항상 말로 보여 준다.
    @ViewBuilder
    private func automationControls(ids: Set<Int>, scenes editScenes: [TrailerEditScene]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                outlinedAction(isSelectingScenes ? "완료" : "선택") { toggleSceneSelecting() }
                outlinedAction("선택 추천", enabled: !ids.isEmpty && !legacyAnalysisPending) {
                    recommendAutomatically(allUnprotected: false)
                }
                .accessibilityHint("고른 클립에 자동 추천을 적용합니다")
            }
            HStack(spacing: 8) {
                outlinedAction("삭제", tint: .red, enabled: !ids.isEmpty) { deleteScenes(ids) }
                Menu {
                    Button { duplicateScenes(ids) } label: { Label("복사", systemImage: "plus.square.on.square") }
                        .disabled(ids.isEmpty)
                    Button {
                        let first = editScenes.firstIndex { ids.contains($0.id) } ?? 0
                        sceneMoveTarget = "\(first + 1)"
                        showingSceneMoveSheet = true
                    } label: { Label("이동", systemImage: "arrow.up.and.down.and.arrow.left.and.right") }
                        .disabled(ids.isEmpty)
                    Divider()
                    recommendationMenuItems
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 22))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("복사·이동·자동 추천 더보기")
            }
            if let automationNotice {
                Text(automationNotice).font(.caption).foregroundStyle(PorcelainMetrics.accent)
            }
        }
        .onChange(of: ids) { _, _ in automationNotice = nil }
    }

    @ViewBuilder
    private var recommendationMenuItems: some View {
        Button("선택한 클립에 추천 적용") { recommendAutomatically(allUnprotected: false) }
        Button("모든 클립에 추천 적용") { recommendAutomatically(allUnprotected: true) }
    }

    /// 예전 ‘자동 추천으로 되돌리기’ 자리: 장면 목록을 버리지 않고 선택 범위에만 추천을 적용하는 메뉴.
    @ViewBuilder
    private var recommendationMenu: some View {
        if scenes != nil {
            Menu("자동 추천") { recommendationMenuItems }
                .disabled(legacyAnalysisPending)
                .font(.ui(.caption)).frame(minHeight: ui(30))
        }
    }

    /// 자동 추천·잠금·타임라인 편집의 마지막 결과 한 줄(관리줄이 보이지 않는 설정 탭에서도 같은 안내를 본다).
    @ViewBuilder
    private var automationNoticeLine: some View {
        if let automationNotice {
            Text(automationNotice).font(.ui(.caption)).foregroundStyle(PorcelainMetrics.accent)
        }
    }

    /// 자동 추천(장면 목록 없음)에서 맞춤·비트 맞춤을 부르면 전체 추천(앵커 포함)을 장면 목록으로 옮긴 뒤 진행한다.
    /// 음악 예산으로 이미 줄어든 `total`이 아니라 전체 추천에서 시작하므로 마지막 샷이 앞에서부터 잘려 나가지 않는다.
    private func materializeSceneEditsIfNeeded() {
        guard mode == .trailer, scenes == nil, !sources.isEmpty else { return }
        let seeded = TrailerPreparedPlan.seedEdits(mode: mode, sources: sources, total: total, clipLength: clipLength, music: music)
        scenes = seeded
        nextSceneID = (seeded.map(\.id).max() ?? 0) + 1
    }

    private func syncTotalToFit(_ selection: TrailerMusicSelection?) {
        guard mode == .trailer, let selection, selection.policy == .fitMusic else { return }
        // 보호한 장면이 음악보다 길면 그 실제 길이가 이긴다. 달성할 수 없는 짧은 목표를 그대로 보이지 않는다.
        total = TrailerSceneEditor.effectiveFitDuration(fitted: selection.fittedDuration, scenes: scenes, cardsDuration: cardsDuration,
                                                           outroLength: outroCard.isEnabled ? outroCard.duration : 0)
    }

    private var durationControls: some View {
        VStack(alignment: .leading, spacing: ui(12)) {
            movieAuxiliaryTools
            clipOrderSection
        }
    }

    /// 공통 영상 클립 길이를 명시적으로 변경한다.
    /// `recommended` = 추천 버튼(보호를 아는 길이). 숫자·−/+·슬라이더는 그 길이 그대로다. 값이 같아도 누른 버튼으로 구분한다.
    private func setExplicitClipLength(_ value: Double, recommended: Bool = false) {
        let computedMaxClip = maximumClipLength
        let maxClip = max(clipLength, computedMaxClip)
        let minClip = min(clipLength, min(0.5, maxClip))
        let valid = value.isFinite ? max(minClip, min(maxClip, value)) : 4.0
        clipLength = valid
        // V1 사진 비율 1회 안전하게 마이그레이션
        for i in sources.indices where sources[i].isImage && sources[i].imageDurationPolicyVersion < 2 {
            sources[i].imageDurationRatio = VideoTrailerPhotoQuality.migrateV1ToV2Ratio(sources[i].imageDurationRatio)
            sources[i].imageDurationPolicyVersion = 2
        }
        if scenes != nil {
            // 1·2·4·6(그 밖의 숫자)은 임팩트 둘레에 정확히, 추천은 동작 전체 보호(Android와 같은 규칙).
            clipChoiceExplicit = !recommended
            TrailerSceneEditor.applyExplicitClipLength(clipLength: valid, scenes: &scenes!, sources: &sources, recommended: recommended)
            let actual = TrailerSceneEditor.outputBodyDuration(scenes ?? [], outroLength: outroCard.isEnabled ? outroCard.duration : 0)
            total = actual
            // 정한 음악 길이·전체 길이는 그대로 상한이다.
            fitManualScenesToMusic()
            refitToBudgetTarget(capOnly: true)
        } else {
            total = VideoTrailerBatchPlan.recommendedBudget(sources: sources, clipLength: valid)
        }
    }

    #if targetEnvironment(macCatalyst)
    private var macHeader: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(settingsTitle).font(.ui(.headline)).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, ui(72))
                HStack {
                    Button("닫기", action: onClose).font(.ui(.body))
                        .frame(minHeight: ui(30)).contentShape(Rectangle())
                    Spacer()
                }
            }
            .padding(.horizontal, ui(16)).padding(.vertical, ui(8))
            Divider()
        }
        .background(.bar)
    }
    #endif

    private func thumbnailImage(for id: Int) -> Binding<UIImage?> {
        Binding(get: { sourceImages[id] }, set: { sourceImages[id] = $0 })
    }

    #if !targetEnvironment(macCatalyst)
    // `location` is in the grid's "trailerOrder" space for both of these.
    private func beginReorder(at location: CGPoint) {
        guard draggedSourceID == nil,
              let source = sources.first(where: { sourceFrames[$0.id]?.contains(location) == true }),
              let frame = sourceFrames[source.id] else { return }
        dragAnchor = CGSize(width: location.x - frame.midX, height: location.y - frame.midY)
        dragLocation = location
        draggedSourceID = source.id
    }

    // Runs on every finger move after the hold, so neighbors reorder live mid-gesture,
    // not only on release.
    private func moveReorder(to location: CGPoint) {
        guard let id = draggedSourceID else { return }
        dragLocation = location
        if let target = sources.first(where: { $0.id != id && sourceFrames[$0.id]?.contains(location) == true }),
           let from = sources.firstIndex(where: { $0.id == id }),
           let to = sources.firstIndex(where: { $0.id == target.id }) {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) {
                sources.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
            }
        }
    }
    #endif

    private func otherLengthButton(value: String, expanded: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text("다른 길이")
                Spacer()
                Text(value).foregroundStyle(.secondary)
                Image(interfaceSystemName: expanded ? "chevron.up" : "chevron.down", pointSize: 11).font(.ui(.caption2))
            }
            .font(.ui(.caption)).frame(minHeight: ui(30)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#if targetEnvironment(macCatalyst)
/// Native pointer drag/drop reorder for Mac Catalyst. Only moves sources while this
/// view's own `onDrag` started the session (tracked via `draggedSourceID`), so an
/// unrelated external drag entering this grid can never reorder sources.
private struct TrailerSourceDropDelegate: DropDelegate {
    let target: VideoTrailerSource
    @Binding var sources: [VideoTrailerSource]
    @Binding var draggedSourceID: Int?
    let reduceMotion: Bool

    func dropEntered(info: DropInfo) {
        guard let draggedSourceID, draggedSourceID != target.id,
              let from = sources.firstIndex(where: { $0.id == draggedSourceID }),
              let to = sources.firstIndex(where: { $0.id == target.id }) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.12)) {
            sources.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        draggedSourceID = nil
        return true
    }
}

/// Catches drops that land in a gap between thumbnails (not on any `TrailerSourceThumbnail`
/// itself) and the pointer leaving the grid altogether, so a drag that ends without ever
/// hitting a thumbnail's own drop target still clears `draggedSourceID` instead of leaving
/// a thumbnail dimmed.
private struct TrailerSourceGridDropDelegate: DropDelegate {
    @Binding var draggedSourceID: Int?
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { draggedSourceID = nil; return true }
    func dropExited(info: DropInfo) { draggedSourceID = nil }
}
#else
/// iPhone reorder hold. One `UILongPressGestureRecognizer` for the whole grid, installed
/// on the enclosing `UIScrollView`: it fails by itself when the finger moves before the
/// one second hold completes, so the scroll view's own pan takes an ordinary swipe that
/// starts on a thumbnail, and once the hold completes it keeps reporting `.changed`
/// positions for live reordering. A SwiftUI `LongPressGesture` sequenced before a
/// zero-distance `DragGesture` on each thumbnail could not give both.
///
/// Reported points are in this view's own bounds. It is the grid's background, so that
/// is the grid's "trailerOrder" coordinate space.
private struct TrailerReorderHold: UIViewRepresentable {
    let canBegin: @MainActor (CGPoint) -> Bool
    let onBegan: @MainActor (CGPoint) -> Void
    let onChanged: @MainActor (CGPoint) -> Void
    let onEnded: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) { context.coordinator.parent = self }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) { coordinator.detach() }

    final class AnchorView: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { coordinator?.detach() } else { coordinator?.attach(anchor: self) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TrailerReorderHold
        private weak var anchor: UIView?
        private var recognizer: UILongPressGestureRecognizer?
        private var isReordering = false

        init(_ parent: TrailerReorderHold) { self.parent = parent }

        func attach(anchor: UIView) {
            detach()
            // The page's scroll view when there is one, otherwise the outermost ancestor;
            // either way `shouldReceive` below limits it to touches on a thumbnail.
            var host = anchor.superview
            while let current = host, !(current is UIScrollView), let next = current.superview { host = next }
            guard let host else { return }
            let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handle(_:)))
            recognizer.minimumPressDuration = 1
            recognizer.delegate = self
            host.addGestureRecognizer(recognizer)
            self.anchor = anchor
            self.recognizer = recognizer
        }

        // Always removes the one recognizer this coordinator added, so re-attaching or
        // tearing the grid down never leaves a second one on the scroll view.
        func detach() {
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            anchor = nil
            guard isReordering else { return }
            isReordering = false
            // Deferred: this can run while SwiftUI is tearing the grid down.
            Task { @MainActor in self.parent.onEnded() }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let anchor else { return false }
            return parent.canBegin(touch.location(in: anchor))
        }

        @objc private func handle(_ recognizer: UILongPressGestureRecognizer) {
            guard let anchor else { return }
            let location = recognizer.location(in: anchor)
            switch recognizer.state {
            case .began:
                isReordering = true
                parent.onBegan(location)
            case .changed:
                if isReordering { parent.onChanged(location) }
            case .ended, .cancelled, .failed:
                if isReordering { parent.onEnded() }
                isReordering = false
            default:
                break
            }
        }
    }
}
#endif

private struct TrailerSourceFramesKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Shows fractional scene lengths like "1.5초" or a randomized photo scene's "2.3초"
/// instead of the truncated "1초" that an `Int` conversion would produce.
private func trailerSceneLengthTitle(_ seconds: Double) -> String {
    "\(seconds.formatted(.number.precision(.fractionLength(0...2))))초"
}

private func trailerSkippedTitle(_ count: Int) -> String {
    "제외됨 \(count)개 · 이 기기에서 풀 수 없는 영상"
}

/// Horizontal bar for the composing step, driven only by the actual count of scene
/// clips already inserted into the composition; never a time-based estimate.
private struct TrailerJoinProgressBar: View {
    let completed: Int
    let total: Int
    var body: some View {
        ProgressView(value: total > 0 ? Double(completed) / Double(total) : 0)
            .progressViewStyle(.linear).frame(width: ui(200))
            .accessibilityLabel("클립 연결 중")
            .accessibilityValue("\(completed) / \(total)")
    }
}

/// Horizontal bar and whole percentage for the final joining step. `progress` is the
/// exporter's own measured value, so nothing here advances on a timer.
private struct TrailerExportProgress: View {
    let progress: Double
    var body: some View {
        HStack(spacing: ui(10)) {
            ProgressView(value: progress).progressViewStyle(.linear).frame(width: ui(200))
            Text("\(Int((progress * 100).rounded(.down)))%").font(.ui(.footnote).weight(.semibold)).monospacedDigit()
                .frame(minWidth: ui(40), alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("이어 붙이는 중")
        .accessibilityValue("\(Int((progress * 100).rounded(.down)))퍼센트")
    }
}

private func trailerDurationTitle(_ seconds: Double) -> String {
    let value = max(0, Int(seconds.rounded()))
    let hours = value / 3600
    let minutes = value / 60 % 60
    let seconds = value % 60
    return [hours > 0 ? "\(hours)시간" : nil, minutes > 0 ? "\(minutes)분" : nil,
            seconds > 0 || value == 0 ? "\(seconds)초" : nil].compactMap { $0 }.joined(separator: " ")
}

/// 0.5초 등 소수점 초를 정확히 표시하는 전체 표시용 포맷터.
private func trailerFullDurationTitle(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0초" }
    let roundedSec = (seconds * 10).rounded() / 10.0
    let totalSecInt = Int(roundedSec)
    let fraction = roundedSec - Double(totalSecInt)
    let hours = totalSecInt / 3600
    let minutes = totalSecInt / 60 % 60
    let remainingSec = totalSecInt % 60
    let hasFraction = abs(fraction) >= 0.05

    let secString: String?
    if hasFraction {
        let secValue = Double(remainingSec) + fraction
        secString = "\(secValue.formatted(.number.precision(.fractionLength(1))))초"
    } else if remainingSec > 0 || (hours == 0 && minutes == 0) {
        secString = "\(remainingSec)초"
    } else {
        secString = nil
    }

    return [hours > 0 ? "\(hours)시간" : nil,
            minutes > 0 ? "\(minutes)분" : nil,
            secString].compactMap { $0 }.joined(separator: " ")
}

/// 후보 버튼용 콤팩트 mm:ss.s 포맷터.
private func trailerCompactDurationTitle(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "00:00" }
    let roundedSec = (seconds * 10).rounded() / 10.0
    let totalSecInt = Int(roundedSec)
    let fraction = roundedSec - Double(totalSecInt)
    let hours = totalSecInt / 3600
    let minutes = totalSecInt / 60 % 60
    let remainingSec = totalSecInt % 60
    let hasFraction = abs(fraction) >= 0.05

    if hours > 0 {
        if hasFraction {
            let secVal = Double(remainingSec) + fraction
            return String(format: "%d:%02d:%04.1f", hours, minutes, secVal)
        } else {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSec)
        }
    } else {
        if hasFraction {
            let secVal = Double(remainingSec) + fraction
            return String(format: "%02d:%04.1f", minutes, secVal)
        } else {
            return String(format: "%02d:%02d", minutes, remainingSec)
        }
    }
}

private struct TrailerChoiceButton: View {
    let title: String
    let selected: Bool
    var height: CGFloat = 44
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: ui(3)) {
                Text(title)
                if selected { Image(interfaceSystemName: "checkmark", pointSize: 11).font(.ui(.caption2)) }
            }
            .font(.ui(.footnote).weight(.medium))
            .frame(maxWidth: .infinity, minHeight: ui(height))
            .background(selected ? Color.accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemFill),
                        in: RoundedRectangle(cornerRadius: ui(8)))
            .overlay { RoundedRectangle(cornerRadius: ui(8)).stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Color.accentColor : Color.primary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

enum TrailerDurationMapping {
    static func position(value: Double, min minVal: Double, max maxVal: Double) -> Double {
        guard maxVal > minVal else { return 0 }
        let clamped = min(maxVal, max(minVal, value))
        return sqrt((clamped - minVal) / (maxVal - minVal))
    }

    static func value(position: Double, min minVal: Double, max maxVal: Double) -> Double {
        let clampedPos = min(1.0, max(0.0, position))
        let raw = minVal + (maxVal - minVal) * (clampedPos * clampedPos)
        let step = adaptiveStep(for: raw)
        let snapped = (raw / step).rounded() * step
        return min(maxVal, max(minVal, snapped))
    }

    static func adaptiveStep(for value: Double) -> Double {
        if value < 10 { return 0.5 }
        if value < 30 { return 1.0 }
        if value < 180 { return 5.0 }
        if value < 600 { return 30.0 }
        return 60.0
    }

    static func formatStep(_ step: Double) -> String {
        if step < 60 {
            if step == step.rounded() {
                return "\(Int(step))초"
            } else {
                return "\(step.formatted(.number.precision(.fractionLength(1))))초"
            }
        } else {
            let mins = Int(step / 60)
            return "\(mins)분"
        }
    }
}

private struct TrailerAdaptiveDurationControl: View {
    let title: String
    let value: Double
    let recommended: Double
    let minValue: Double
    let maxValue: Double
    let isNonlinear: Bool
    let explanation: String?
    let formatValue: (Double) -> String
    var candidateFormatValue: ((Double) -> String)? = nil
    /// 추천 양옆의 고정 선택지(전체 길이 줄: 3분 | 추천 | 5분, 클립 길이 줄: 1, 2 | 추천 | 4, 6). nil이면 추천의 한 단계 아래·위 후보.
    var fixedChoices: (lower: [Double], higher: [Double])? = nil
    /// 클립 길이 줄: 추천과 같은 값의 숫자를 누른 것과 추천을 누른 것을 구분한다(nil이면 값으로, 기존과 같음).
    var recommendedActive: Bool? = nil
    var onRecommended: (() -> Void)? = nil
    let onCommit: (Double) -> Void

    /// 고정 선택지 하나: 다른 후보 버튼과 같은 모양이고 범위 밖이면 비활성.
    private func fixedChoiceButton(_ choice: Double, formatter: @escaping (Double) -> String) -> some View {
        let usable = choice >= minValue - 0.0001 && choice <= maxValue + 0.0001
        let selected = usable && recommendedActive != true && abs(displayValue - choice) < 0.01
        return Button {
            onCommit(choice)
        } label: {
            Text(formatter(choice))
                .font(.ui(.footnote).weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: ui(44))
                .background(selected ? Color.accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemFill),
                            in: RoundedRectangle(cornerRadius: ui(8)))
                .overlay {
                    RoundedRectangle(cornerRadius: ui(8)).stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(!usable)
        .opacity(usable ? 1.0 : 0.35)
        .accessibilityLabel(formatValue(choice))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @State private var draggingValue: Double? = nil

    private var displayValue: Double {
        draggingValue ?? value
    }

    var body: some View {
        let isControlEnabled = maxValue > minValue
        let clampedRec = min(maxValue, max(minValue, recommended))
        let lowerStep = TrailerDurationMapping.adaptiveStep(for: max(minValue, clampedRec - 0.001))
        let lowerCandidate = min(maxValue, max(minValue, ((clampedRec - lowerStep) / lowerStep).rounded() * lowerStep))
        let showLower = isControlEnabled && lowerCandidate < clampedRec && abs(lowerCandidate - clampedRec) >= 0.01

        let higherStep = TrailerDurationMapping.adaptiveStep(for: clampedRec)
        let higherCandidate = min(maxValue, max(minValue, ((clampedRec + higherStep) / higherStep).rounded() * higherStep))
        let showHigher = isControlEnabled && higherCandidate > clampedRec && abs(higherCandidate - clampedRec) >= 0.01

        let isRecSelected = isControlEnabled && recommendedActive != false && abs(displayValue - clampedRec) < 0.01
        let isLowerSelected = showLower && abs(displayValue - lowerCandidate) < 0.01
        let isHigherSelected = showHigher && abs(displayValue - higherCandidate) < 0.01

        let stepDown = TrailerDurationMapping.adaptiveStep(for: max(minValue, displayValue - 0.001))
        let stepUp = TrailerDurationMapping.adaptiveStep(for: displayValue)
        let candidateFormatter = candidateFormatValue ?? formatValue

        let sliderMin = minValue
        let sliderMax = max(minValue + 0.001, maxValue)

        VStack(alignment: .leading, spacing: ui(6)) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.ui(.subheadline).weight(.semibold))
                Spacer()
                Text(formatValue(displayValue))
                    .font(.ui(.title3).weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(Color.accentColor)
            }

            HStack(spacing: ui(4)) {
                // Minus button
                Button {
                    let nextVal = min(maxValue, max(minValue, displayValue - stepDown))
                    onCommit(nextVal)
                } label: {
                    Text("-\(TrailerDurationMapping.formatStep(stepDown))")
                        .font(.ui(.footnote).weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: ui(44))
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: ui(8)))
                }
                .buttonStyle(.plain)
                .disabled(!isControlEnabled || displayValue <= minValue)
                .opacity((!isControlEnabled || displayValue <= minValue) ? 0.35 : 1.0)
                .accessibilityLabel("\(TrailerDurationMapping.formatStep(stepDown)) 줄이기")

                // Lower candidate
                if let fixedChoices {
                    ForEach(fixedChoices.lower, id: \.self) { fixedChoiceButton($0, formatter: candidateFormatter) }
                } else if showLower {
                    Button {
                        onCommit(lowerCandidate)
                    } label: {
                        Text(candidateFormatter(lowerCandidate))
                            .font(.ui(.footnote).weight(.medium))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity, minHeight: ui(44))
                            .background(isLowerSelected ? Color.accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: ui(8)))
                            .overlay {
                                RoundedRectangle(cornerRadius: ui(8)).stroke(isLowerSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(!isControlEnabled)
                    .opacity(isControlEnabled ? 1.0 : 0.35)
                    .accessibilityLabel(formatValue(lowerCandidate))
                    .accessibilityAddTraits(isLowerSelected ? .isSelected : [])
                } else {
                    Button {} label: {
                        Text("-")
                            .font(.ui(.footnote))
                            .frame(maxWidth: .infinity, minHeight: ui(44))
                            .background(Color(uiColor: .tertiarySystemFill).opacity(0.35), in: RoundedRectangle(cornerRadius: ui(8)))
                    }
                    .buttonStyle(.plain)
                    .disabled(true)
                    .opacity(0.3)
                }

                // Recommended candidate (centered)
                Button {
                    if let onRecommended { onRecommended() } else { onCommit(clampedRec) }
                } label: {
                    VStack(spacing: ui(1)) {
                        Text(candidateFormatter(clampedRec))
                            .font(.ui(.footnote).weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text("추천").font(.system(size: ui(9), weight: .bold))
                            .padding(.horizontal, ui(4)).padding(.vertical, ui(1))
                            .background(isRecSelected ? Color.accentColor : Color.secondary.opacity(0.2), in: Capsule())
                            .foregroundStyle(isRecSelected ? Color.white : Color.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: ui(44))
                    .background(isRecSelected ? Color.accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemFill),
                                in: RoundedRectangle(cornerRadius: ui(8)))
                    .overlay {
                        RoundedRectangle(cornerRadius: ui(8)).stroke(isRecSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!isControlEnabled)
                .opacity(isControlEnabled ? 1.0 : 0.35)
                .accessibilityLabel("\(formatValue(clampedRec)), 추천")
                .accessibilityAddTraits(isRecSelected ? .isSelected : [])

                // Higher candidate
                if let fixedChoices {
                    ForEach(fixedChoices.higher, id: \.self) { fixedChoiceButton($0, formatter: candidateFormatter) }
                } else if showHigher {
                    Button {
                        onCommit(higherCandidate)
                    } label: {
                        Text(candidateFormatter(higherCandidate))
                            .font(.ui(.footnote).weight(.medium))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity, minHeight: ui(44))
                            .background(isHigherSelected ? Color.accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: ui(8)))
                            .overlay {
                                RoundedRectangle(cornerRadius: ui(8)).stroke(isHigherSelected ? Color.accentColor : Color.clear, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(!isControlEnabled)
                    .opacity(isControlEnabled ? 1.0 : 0.35)
                    .accessibilityLabel(formatValue(higherCandidate))
                    .accessibilityAddTraits(isHigherSelected ? .isSelected : [])
                } else {
                    Button {} label: {
                        Text("-")
                            .font(.ui(.footnote))
                            .frame(maxWidth: .infinity, minHeight: ui(44))
                            .background(Color(uiColor: .tertiarySystemFill).opacity(0.35), in: RoundedRectangle(cornerRadius: ui(8)))
                    }
                    .buttonStyle(.plain)
                    .disabled(true)
                    .opacity(0.3)
                }

                // Plus button
                Button {
                    let nextVal = min(maxValue, max(minValue, displayValue + stepUp))
                    onCommit(nextVal)
                } label: {
                    Text("+\(TrailerDurationMapping.formatStep(stepUp))")
                        .font(.ui(.footnote).weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: ui(44))
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: ui(8)))
                }
                .buttonStyle(.plain)
                .disabled(!isControlEnabled || displayValue >= maxValue)
                .opacity((!isControlEnabled || displayValue >= maxValue) ? 0.35 : 1.0)
                .accessibilityLabel("\(TrailerDurationMapping.formatStep(stepUp)) 늘리기")
            }

            // Slider immediately below
            if isNonlinear {
                Slider(
                    value: Binding(
                        get: {
                            TrailerDurationMapping.position(value: displayValue, min: sliderMin, max: sliderMax)
                        },
                        set: { pos in
                            let val = TrailerDurationMapping.value(position: pos, min: sliderMin, max: sliderMax)
                            draggingValue = val
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        if !editing {
                            let finalVal = draggingValue ?? displayValue
                            draggingValue = nil
                            onCommit(finalVal)
                        }
                    }
                )
                .disabled(!isControlEnabled)
                .accessibilityLabel(title)
                .accessibilityValue(formatValue(displayValue))
                .accessibilityAdjustableAction { direction in
                    guard isControlEnabled else { return }
                    switch direction {
                    case .increment:
                        let step = TrailerDurationMapping.adaptiveStep(for: displayValue)
                        onCommit(min(maxValue, max(minValue, displayValue + step)))
                    case .decrement:
                        let step = TrailerDurationMapping.adaptiveStep(for: max(minValue, displayValue - 0.001))
                        onCommit(min(maxValue, max(minValue, displayValue - step)))
                    @unknown default:
                        break
                    }
                }
            } else {
                Slider(
                    value: Binding(
                        get: { displayValue },
                        set: { val in
                            let step = TrailerDurationMapping.adaptiveStep(for: val)
                            let snapped = min(sliderMax, max(sliderMin, (val / step).rounded() * step))
                            draggingValue = snapped
                        }
                    ),
                    in: sliderMin...sliderMax,
                    onEditingChanged: { editing in
                        if !editing {
                            let finalVal = draggingValue ?? displayValue
                            draggingValue = nil
                            onCommit(finalVal)
                        }
                    }
                )
                .disabled(!isControlEnabled)
                .accessibilityLabel(title)
                .accessibilityValue(formatValue(displayValue))
                .accessibilityAdjustableAction { direction in
                    guard isControlEnabled else { return }
                    switch direction {
                    case .increment:
                        let step = TrailerDurationMapping.adaptiveStep(for: displayValue)
                        onCommit(min(maxValue, max(minValue, displayValue + step)))
                    case .decrement:
                        let step = TrailerDurationMapping.adaptiveStep(for: max(minValue, displayValue - 0.001))
                        onCommit(min(maxValue, max(minValue, displayValue - step)))
                    @unknown default:
                        break
                    }
                }
            }

            if let explanation {
                Text(explanation)
                    .font(.ui(.caption))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// Shape proportions, 32pt frame and selected outline imported from HanClip's AspectRatioIcon.
/// `ratio == nil` is 원본: a dashed 4:3 frame stands for "whatever the first video is".
private struct TrailerAspectRatioIcon: View {
    let ratio: OutputAspectRatio?
    let isSelected: Bool
    let label: String
    private var rectangleSize: CGSize {
        let size = ratio?.renderSize ?? CGSize(width: 4, height: 3)
        let aspect = size.width / size.height
        return aspect >= 1 ? CGSize(width: ui(30), height: ui(30) / aspect) : CGSize(width: ui(30) * aspect, height: ui(30))
    }
    var body: some View {
        VStack(spacing: ui(4)) {
            ZStack {
                RoundedRectangle(cornerRadius: ui(10)).fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                RoundedRectangle(cornerRadius: ui(3))
                    .stroke(isSelected ? Color.accentColor : Color.secondary, style: StrokeStyle(lineWidth: 2, dash: ratio == nil ? [ui(4), ui(3)] : []))
                    .frame(width: rectangleSize.width, height: rectangleSize.height)
            }
            .frame(width: ui(44), height: ui(44))
            .overlay {
                RoundedRectangle(cornerRadius: ui(10))
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.72), lineWidth: isSelected ? 2 : 1)
            }
            Text(label)
                .font(.ui(.caption).weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minWidth: ui(48), minHeight: ui(44))
        .contentShape(Rectangle())
    }
}

private struct TrailerSourceThumbnail: View {
    let source: VideoTrailerSource
    let number: Int
    @Binding var image: UIImage?
    var isRevealed: Bool
    var onTap: () -> Void
    var onRemove: () -> Void

    // The original filename's extension first, since the staged copy is just this run's
    // temporary working file; only when the name has none do we fall back to the
    // original content type's UTType, never the temp file's own path extension.
    private var imageExtensionLabel: String? {
        let nameExtension = (source.name as NSString).pathExtension
        if !nameExtension.isEmpty { return nameExtension.uppercased() }
        if let identifier = source.contentTypeIdentifier, let type = UTType(identifier),
           let typeExtension = type.preferredFilenameExtension {
            return typeExtension.uppercased()
        }
        return nil
    }

    var body: some View {
        // The square comes from this fill alone: a Color has no intrinsic size, so the
        // loaded image's own portrait/landscape shape can never stretch the cell. All
        // content is an overlay laid out in exactly those square bounds.
        Color(uiColor: .tertiarySystemFill)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                        if let image {
                            Image(uiImage: image).resizable().scaledToFill()
                                .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                                .allowsHitTesting(false)
                        } else {
                            Image(interfaceSystemName: "film").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if isRevealed {
                            Color.black.opacity(0.35)
                            Button(action: onRemove) {
                                Image(interfaceSystemName: "trash.fill", pointSize: 16).font(.ui(.callout).weight(.semibold)).foregroundStyle(.white)
                                    .padding(ui(8)).background(.black.opacity(0.65), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityLabel("\(source.name) 이 예고편에서 제거")
                        }
                        if source.isImage, let label = imageExtensionLabel {
                            Text(label).font(.system(size: ui(9), weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, ui(4)).padding(.vertical, ui(2))
                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: ui(4)))
                                .padding(ui(5))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                    .clipped()
                }
            }
        .clipShape(RoundedRectangle(cornerRadius: ui(10)))
        .overlay(alignment: .topLeading) {
            // Drawn in its own overlay, above the clipped image/placeholder content,
            // so the source-order badge is never cropped by the thumbnail's own clipping.
            Text("\(number)").font(.ui(.caption).weight(.bold)).foregroundStyle(.white)
                .padding(ui(6)).background(.black.opacity(0.65), in: Circle()).padding(ui(5))
        }
        .contentShape(RoundedRectangle(cornerRadius: ui(10)))
        .onTapGesture(perform: onTap)
        .accessibilityLabel("\(number)번째 영상, \(source.name)")
        .accessibilityValue("원본 \(trailerDurationTitle(source.duration))")
        .accessibilityAction(named: "이 예고편에서 제거", onRemove)
        .task(id: source.id) {
            guard image == nil else { return }
            if source.isImage {
                if let loaded = await trailerThumbnailImage(at: source.url, maxPixelSize: 240), !Task.isCancelled { image = loaded }
                return
            }
            let asset = AVURLAsset(url: source.url)
            if #available(iOS 17, macOS 14, macCatalyst 17, *) {
                do {
                    let cgImage = try await RepresentativeVideoFrame.extract(
                        asset: asset, anchor: source.plan.analysis.peakTime,
                        appliesPreferredTrackTransform: true, maximumSize: CGSize(width: 240, height: 240))
                    if !Task.isCancelled { image = UIImage(cgImage: cgImage) }
                    return
                } catch is CancellationError {
                    // A cancelled helper request ends here; it never falls back to the
                    // plain generator below.
                    return
                } catch {
                    // Any other failure falls back to the existing single-frame path.
                }
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            do {
                let frame = try await generator.image(at: CMTime(seconds: source.plan.analysis.peakTime, preferredTimescale: 600))
                if !Task.isCancelled { image = UIImage(cgImage: frame.image) }
            } catch { }
        }
    }
}

@MainActor
final class VideoTrailerModel: ObservableObject {
    let generalMovie: Bool
    init(generalMovie: Bool = false) { self.generalMovie = generalMovie }
    private(set) var savedRecordID: UUID?
    @Published private(set) var status = ""
    @Published private(set) var isBusy = false
    @Published private(set) var error: String?
    @Published private(set) var sources: [VideoTrailerSource] = []
    @Published private(set) var scenes: [VideoTrailerScene] = []
    @Published private(set) var outputURL: URL?
    @Published private(set) var isSaved = false
    @Published private(set) var aspectRatio: OutputAspectRatio?
    /// Items whose image/video decode validation failed and were skipped without
    /// aborting the rest of the batch (e.g. a folder containing an undecodable clip).
    @Published private(set) var skippedCount = 0
    /// Offending items isolated via recursive bisect and recovered as still photo clips.
    @Published private(set) var recoveredCount = 0
    /// The exporter's own measured progress while the final joining runs, otherwise nil.
    /// Reaches 1 only after the export session reports completion.
    @Published private(set) var exportProgress: Double?
    /// Count of scene clips actually inserted into the composition so far, out of the
    /// actual count selected for this attempt. Never a fabricated/time-based estimate;
    /// reset to a fresh actual total on every start, retry, decode-exclusion pass and
    /// photo-render failure, and cleared on cancel/failure/cleanup.
    @Published private(set) var joinProgress: (completed: Int, total: Int)?
    /// The music mixed into the current output, nil for a plain one. Changes only
    /// together with `outputURL`, after a new export has been verified.
    @Published private(set) var music: TrailerMusicSelection?
    /// The current output's plan before any fitting to the music's length.
    @Published private(set) var baseScenes: [VideoTrailerScene] = []
    /// The sources are staged (and, for a trailer, analysed) and nothing has been joined,
    /// encoded or exported: that only starts when the user asks for it in the editor.
    @Published private(set) var isAwaitingSettings = false
    /// 지금 `outputURL`을 만든 편집 상태. 편집이 이것과 다르면 그 영상은 지난 결과다.
    @Published private(set) var outputRevision: TrailerOutputRevision?
    /// 지금 돌고 있는 렌더가 찍어 둔 편집 상태. 렌더가 끝나거나 멈추면 nil.
    @Published private(set) var renderingRevision: TrailerOutputRevision?
    /// 지금 렌더가 시작 때 고정한 장면 목록. 진행 중 소리 없는 정지 장면을 차례로 보여 줄 때만 쓴다.
    @Published private(set) var renderPlan: [VideoTrailerScene] = []
    /// 완성 영상의 저장·공유 이름(yyMMdd-HHmmss-예고편/뮤비.mp4). 완성 시각 기준이다.
    @Published private(set) var outputName: String?
    /// 폰하드가 실제로 받아 기록한 이름. 저장이 확인된 뒤에만 있다.
    @Published private(set) var savedFilename: String?
    /// 렌더 한 번의 식별자. 이 값이 바뀐 뒤 끝난 렌더는 결과를 내놓지 않는다.
    private var runID: UUID?
    private var mode = VideoTrailerMode.trailer
    private var task: Task<Void, Never>?
    private var directory: URL?
    /// Measured loudness of each staged video's own sound, kept for the session.
    private var activityBySourceID: [Int: AudioActivityEnvelope] = [:]
    /// Session-owned copies of picked music, by PhoneHard record. The render only ever
    /// reads these, never the file in PhoneHard.
    private var musicSnapshots: [UUID: URL] = [:]
    /// 음성 해설 id → 이 세션 작업 폴더 안의 사본. 저장이 성공해야 프로젝트 사본이 기준이 된다.
    private(set) var voiceFiles: [UUID: URL] = [:]
    /// Every item has been staged or skipped. False while they are still coming in, so a
    /// reopened editor fetches the rest instead of treating a part as the whole.
    private(set) var isStaged = false
    /// The running work was cancelled by `suspend`, not by `stop`: only what that one
    /// attempt made is removed.
    private(set) var isSuspending = false
    private var isSaving = false
    private var exporter: AVAssetExportSession?
    private var awakeActivityID: UUID?
    /// Ids removed from this trailer by the user; never re-downloaded or re-added,
    /// even though the originating item is still present in `items`.
    private var removedSourceIDs: Set<Int> = []
    /// Ids that failed decode validation in this workspace; a regeneration keeps the
    /// user's remaining selection sparse instead of staging and probing them again.
    private var skippedSourceIDs: Set<Int> = []
    /// Set once every staged photo's own quality/similarity scene duration has been
    /// measured, so a regenerate or reopen never re-decodes photos already scored.
    private var photoDurationsAnalyzed = false
    /// Staged videos whose highlight analysis really ran. A session opened as 뮤직비디오
    /// stages without it, so returning to 예고편 analyses the rest first.
    private var highlightAnalyzedIDs: Set<Int> = []
    /// 구버전으로 저장되어 타격 검증 정보가 없는 영상. 다시 분석해 반영하기 전까지 저장본에도 "검증 정보 없음"으로 남긴다.
    private(set) var unverifiedAnalysisIDs: Set<Int> = []
    private var analysisRefreshTask: Task<Void, Never>?
    /// 구버전 저장본의 재분석이 아직 끝나지 않았다(남은 검증 정보 없는 영상이 있고 재분석 작업이 돈다).
    @Published private(set) var isRefreshingLegacyAnalysis = false
    /// Stable identity for this model in the log so cancel/cleanup/release lines can be
    /// matched with the run they belong to without naming any file.
    private let identity = String(UUID().uuidString.prefix(8))
    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.armsone.nasfinder",
        category: "video-trailer"
    )

    /// Measures every staged photo once (bounded-memory, on-device, no network) and sets
    /// each one's own `imageDurationRatio` from its quality rank among this batch's photos
    /// and how closely it resembles a better-ranked one. A photo that fails to decode here
    /// (already validated when staged, so this is never expected) keeps a neutral middle
    /// ratio rather than a fabricated score.
    private func applyPhotoDurationRatios() async throws {
        let imageSources = sources.filter(\.isImage)
        guard !imageSources.isEmpty else { return }
        let snapshot = imageSources.map { (id: $0.id, url: $0.url) }
        try Task.checkCancellation()
        // The measurement itself (quality/fingerprint decode plus the optional DINO
        // similarity AND-gate) never touches the main actor: only the finished ratio
        // dictionary comes back here, and only this one commit ever applies it.
        let handle = Task.detached(priority: .userInitiated) { () throws -> (ratios: [Int: Double], groups: [Int: Int]) in
            var measurements: [(id: Int, measurement: VideoTrailerPhotoQuality.Measurement?)] = []
            for item in snapshot {
                try Task.checkCancellation()
                measurements.append((item.id, await VideoTrailerPhotoQuality.measure(fileAt: item.url)))
            }
            try Task.checkCancellation()
            var dinoEmbeddings: [Int: [Float]]?
            if #available(iOS 17, macOS 14, macCatalyst 17, *) {
                dinoEmbeddings = try await VideoTrailerPhotoSimilarityGate.embeddings(for: snapshot)
            }
            try Task.checkCancellation()
            return VideoTrailerPhotoQuality.planningGroups(for: measurements, dinoEmbeddings: dinoEmbeddings)
        }
        let ratios = try await withTaskCancellationHandler {
            try await handle.value
        } onCancel: {
            handle.cancel()
        }
        try Task.checkCancellation()
        // Commit only if the staged photo batch is still exactly what was measured; a
        // removal, retry restage or reorder-by-identity change in the meantime discards
        // this result rather than applying it to sources it no longer matches.
        let currentImageSources = sources.filter(\.isImage)
        let currentMap = Dictionary(uniqueKeysWithValues: currentImageSources.map { ($0.id, $0.url) })
        let snapshotMap = Dictionary(uniqueKeysWithValues: snapshot)
        guard currentMap == snapshotMap else { return }
        for index in sources.indices {
            sources[index].photoGroup = ratios.groups[sources[index].id]
            if let ratio = ratios.ratios[sources[index].id] {
                sources[index].imageDurationRatio = ratio
                sources[index].imageDurationPolicyVersion = 2
            }
        }
    }

    static func imageCaptureDate(at url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.timeZone = TimeZone.current
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String, let date = formatter.date(from: raw) {
            return date
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let raw = tiff[kCGImagePropertyTIFFDateTime] as? String, let date = formatter.date(from: raw) {
            return date
        }
        return nil
    }

    /// Counts and sizes only, so the failure log shows which of this run's own
    /// temporary files were still in place without naming any of them.
    static func workspaceState(directory: URL?, output: URL?, sources: [VideoTrailerSource]) -> String {
        let files = FileManager.default
        let missing = sources.filter { !files.fileExists(atPath: $0.url.path) }.count
        let bytes = output.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? -1
        return "workspace \(directory.map { files.fileExists(atPath: $0.path) ? 1 : 0 } ?? -1)"
            + " output \(output.map { files.fileExists(atPath: $0.path) ? 1 : 0 } ?? -1) bytes \(bytes)"
            + " staged \(sources.count) missing \(missing) app \(UIApplication.shared.applicationState.rawValue)"
    }

    var recommendedClipLength: Double { Self.recommendedLength(sources) }
    static func recommendedLength(_ sources: [VideoTrailerSource]) -> Double {
        // Photos never count, and a short video no longer shortens the common length.
        VideoTrailerBatchPlan.recommendedClipLength(sources)
    }

    private static let maximumItemsPerComposition = 15

    /// Only a failure that really points at one source's media may be bisected down to
    /// that source. Anything else (cancel, disk, permission, system/media services,
    /// encoder, or an error nobody classified) is rethrown so it is never mistaken for a
    /// bad item and silently dropped. A global cause anywhere in the chain wins over an
    /// outer media error.
    nonisolated private static func isBisectableSourceFailure(_ error: Error) -> Bool {
        var chain: [Error] = []
        var current: Error? = error
        while let link = current, chain.count < 8 {
            if link is CancellationError { return false }
            chain.append(link)
            current = (link as NSError).userInfo[NSUnderlyingErrorKey] as? Error
        }
        if chain.contains(where: isGlobalFailure) { return false }
        return chain.contains(where: isSourceMediaFailure)
    }

    nonisolated private static func isGlobalFailure(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        switch ns.domain {
        case NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain:
            // Every filesystem or transport failure (missing/unreadable file, I/O error,
            // disk, permission, network) is infrastructure, never a bad source's media.
            return true
        case AVFoundationErrorDomain:
            return [-11878 /* AVErrorOperationCancelled */,
                    -11807 /* AVErrorDiskFull */,
                    -11819 /* AVErrorMediaServicesWereReset */,
                    -11847 /* AVErrorOperationInterrupted */,
                    -11835 /* AVErrorClientIsNotAuthorized */,
                    -11852 /* AVErrorClientIsNotAuthorizedToUseDevice */].contains(ns.code)
        default:
            return false
        }
    }

    nonisolated private static func isSourceMediaFailure(_ error: Error) -> Bool {
        if error is MediaError { return true }
        if let clipError = error as? VideoTrailerImageClip.ClipError { return clipError == .decodeFailed }
        let ns = error as NSError
        guard ns.domain == AVFoundationErrorDomain else { return false }
        return [-11821 /* AVErrorDecodeFailed */,
                -11822 /* AVErrorInvalidSourceMedia */,
                -11828 /* AVErrorFileFormatNotRecognized */,
                -11829 /* AVErrorFileFailedToParse */].contains(ns.code)
    }

    /// True when cancel, filesystem/transport, permission or system/media-services is
    /// anywhere in the chain.
    nonisolated private static func hasGlobalFailure(_ error: Error) -> Bool {
        errorChain(error).contains(where: isGlobalFailure)
    }

    nonisolated private static func errorChain(_ error: Error) -> [Error] {
        var chain: [Error] = []
        var current: Error? = error
        while let link = current, chain.count < 8 {
            chain.append(link)
            current = (link as NSError).userInfo[NSUnderlyingErrorKey] as? Error
        }
        return chain
    }

    /// A frame request that only failed to produce an image for this media. Anything
    /// unknown, or with a global cause in its chain, is not ordinary and must be thrown.
    nonisolated private static func isOrdinaryFrameFailure(_ error: Error) -> Bool {
        let chain = errorChain(error)
        if chain.contains(where: isGlobalFailure) { return false }
        return chain.contains { link in
            if isSourceMediaFailure(link) { return true }
            let ns = link as NSError
            return ns.domain == AVFoundationErrorDomain
                && [-11832 /* AVErrorNoImageAtTime */,
                    -11833 /* AVErrorDecoderNotFound */].contains(ns.code)
        }
    }

    nonisolated static func extractStillImage(
        source: VideoTrailerSource,
        at timeSeconds: Double,
        maxPixelSize: CGFloat = 1920
    ) async throws -> UIImage? {
        try Task.checkCancellation()
        if source.isImage {
            // A throwing read, so a missing or unreadable file propagates; only a readable
            // but undecodable image falls back to the thumbnail decode.
            let data = try Data(contentsOf: source.url, options: .mappedIfSafe)
            try Task.checkCancellation()
            if let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 {
                return image
            }
            return await trailerThumbnailImage(at: source.url, maxPixelSize: maxPixelSize)
        }
        let asset = AVURLAsset(url: source.url)
        let anchorTime = (timeSeconds.isFinite && timeSeconds >= 0) ? timeSeconds : source.plan.analysis.peakTime
        if #available(iOS 17, macOS 14, macCatalyst 17, *) {
            do {
                let cgImage = try await RepresentativeVideoFrame.extract(
                    asset: asset,
                    anchor: anchorTime,
                    appliesPreferredTrackTransform: true,
                    maximumSize: CGSize(width: maxPixelSize, height: maxPixelSize)
                )
                return UIImage(cgImage: cgImage)
            } catch {
                // Only an ordinary frame/decode failure falls through to the generator.
                if hasGlobalFailure(error) { throw error }
            }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let requestedTime = CMTime(seconds: max(0, anchorTime), preferredTimescale: 600)
        do {
            let frame = try await generator.image(at: requestedTime)
            return UIImage(cgImage: frame.image)
        } catch {
            if !isOrdinaryFrameFailure(error) { throw error }
        }
        try Task.checkCancellation()
        do {
            let frame = try await generator.image(at: .zero)
            return UIImage(cgImage: frame.image)
        } catch {
            if !isOrdinaryFrameFailure(error) { throw error }
        }
        return nil
    }

    /// 장면 자막을 내보낼 영상 위에 그리는 층. 미리보기의 `CaptionOverlayView`와 같은 위치·크기 비율·글꼴·색·그림자를 쓴다.
    private static func captionAnimationTool(
        _ windows: [(caption: TrailerCaption, start: Double, duration: Double)],
        renderSize: CGSize
    ) -> AVVideoCompositionCoreAnimationTool {
        let frame = CGRect(origin: .zero, size: renderSize)
        let parent = CALayer()
        parent.frame = frame
        // 위쪽이 0인 좌표로 자막 위치를 미리보기와 같게 둔다.
        parent.isGeometryFlipped = true
        let videoLayer = CALayer()
        videoLayer.frame = frame
        parent.addSublayer(videoLayer)

        for window in windows where window.duration > 0 {
            let caption = window.caption
            guard let image = TrailerCaptionRenderer.renderImage(
                text: caption.text,
                fontName: caption.fontName,
                captionSize: caption.captionSize,
                textColorHex: caption.colorHex,
                hasShadow: caption.hasShadow,
                shadowColorHex: caption.shadowColorHex,
                shadowOpacity: caption.shadowOpacity,
                lineSpacing: caption.lineSpacing,
                column: caption.column,
                row: caption.row,
                renderSize: renderSize
            ) else { continue }

            let textLayer = CALayer()
            textLayer.frame = frame
            textLayer.contents = image.cgImage
            textLayer.contentsGravity = .resize
            textLayer.contentsScale = 1
            textLayer.opacity = 0

            let show = CAKeyframeAnimation(keyPath: "opacity")
            show.values = [1, 1]
            show.keyTimes = [0, 1]
            show.beginTime = AVCoreAnimationBeginTimeAtZero + window.start
            show.duration = window.duration
            show.isRemovedOnCompletion = false
            show.fillMode = .removed
            textLayer.add(show, forKey: "caption-visible")
            parent.addSublayer(textLayer)
        }
        return AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: videoLayer, in: parent)
    }

    private func renderSceneGroup(
        scenes: [VideoTrailerScene],
        renderSize: CGSize,
        outputURL: URL,
        generationSeed: Int,
        sourceByID: [Int: VideoTrailerSource],
        directory: URL,
        attemptFiles: inout [URL],
        imageClipCache: inout [String: URL]
    ) async throws {
        try Task.checkCancellation()
        guard !scenes.isEmpty else { throw TrailerError.exportFailed }
        // Registered before anything is written, and removed again unless this attempt
        // finishes: a cancelled or failed group never leaves its output behind.
        attemptFiles.append(outputURL)
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: outputURL) } }
        let composition = AVMutableComposition()
        guard let outputVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw TrailerError.exportUnavailable
        }
        let outputAudio = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )
        var cursor = CMTime.zero
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var originalVolumes: [(range: CMTimeRange, volume: Float)] = []
        var captionWindows: [(caption: TrailerCaption, start: Double, duration: Double)] = []

        for segment in scenes {
            try Task.checkCancellation()
            guard let source = sourceByID[segment.sourceID] else { throw TrailerError.exportFailed }
            let naturalSize: CGSize
            let transform: CGAffineTransform
            let video: AVAssetTrack
            let asset: AVURLAsset
            if source.isImage {
                let photoRenderSize = Self.photoRenderSize(for: renderSize)
                let framing: VideoTrailerImageClip.Framing? = (segment.fitsFrame || segment.offsetX != 0 || segment.offsetY != 0)
                    ? .init(fitsFrame: segment.fitsFrame, offsetX: segment.offsetX, offsetY: segment.offsetY) : nil
                let framingKey = framing.map { "\($0.fitsFrame ? "fit" : "fill")\($0.offsetX),\($0.offsetY)" } ?? "auto"
                let stableSeed = VideoTrailerImageClip.stableSeedInt(for: source.name)
                let cacheKey = "\(source.id):\(source.name):\(Int64((segment.length * 600).rounded())):\(Int(photoRenderSize.width))x\(Int(photoRenderSize.height)):\(framingKey)"
                let clipURL: URL
                if let cached = imageClipCache[cacheKey], FileManager.default.fileExists(atPath: cached.path) {
                    clipURL = cached
                } else {
                    clipURL = directory.appendingPathComponent("image-clip-\(segment.id)-\(UUID().uuidString).mov")
                    attemptFiles.append(clipURL)
                    let sourceName = source.name
                    let renderTask = Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        try VideoTrailerImageClip.render(
                            imageURL: source.url,
                            duration: segment.length,
                            renderSize: photoRenderSize,
                            outputURL: clipURL,
                            seed: stableSeed,
                            framing: framing,
                            sourceIdentity: sourceName
                        )
                    }
                    do {
                        try await withTaskCancellationHandler {
                            try await renderTask.value
                        } onCancel: {
                            renderTask.cancel()
                        }
                    } catch {
                        try? FileManager.default.removeItem(at: clipURL)
                        throw error
                    }
                    imageClipCache[cacheKey] = clipURL
                }
                try Task.checkCancellation()
                asset = AVURLAsset(url: clipURL)
                guard let imageVideo = try await asset.loadTracks(withMediaType: .video).first else {
                    throw TrailerError.exportFailed
                }
                video = imageVideo
                naturalSize = photoRenderSize
                transform = CGAffineTransform(
                    scaleX: renderSize.width / photoRenderSize.width,
                    y: renderSize.height / photoRenderSize.height
                )
            } else {
                asset = AVURLAsset(url: source.url)
                guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                    throw MediaError.videoTrackUnavailable
                }
                video = videoTrack
                naturalSize = try await video.load(.naturalSize)
                transform = try await video.load(.preferredTransform)
            }
            guard naturalSize.width > 0, naturalSize.height > 0 else { throw TrailerError.exportUnavailable }
            let range = source.isImage
                ? CMTimeRange(start: .zero, duration: CMTime(seconds: segment.length, preferredTimescale: 600))
                : CMTimeRange(start: CMTime(seconds: segment.start, preferredTimescale: 600),
                              duration: CMTime(seconds: segment.length, preferredTimescale: 600))
            try outputVideo.insertTimeRange(range, of: video, at: cursor)
            if !source.isImage, !segment.muted, let audio = try await asset.loadTracks(withMediaType: .audio).first, let outputAudio,
               try await audio.load(.isDecodable) {
                let audioRange = try await audio.load(.timeRange)
                let overlap = CMTimeRangeGetIntersection(range, otherRange: audioRange)
                if overlap.duration.seconds > 0 {
                    let audioStart = CMTimeAdd(cursor, CMTimeSubtract(overlap.start, range.start))
                    try outputAudio.insertTimeRange(overlap, of: audio, at: audioStart)
                    originalVolumes.append((CMTimeRange(start: audioStart, duration: overlap.duration),
                                            Float(min(1, max(0, segment.volume)))))
                }
            }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: outputVideo)
            layer.setTransform(source.isImage ? transform : (segment.fitsFrame
                ? TrailerOutputRenderer.aspectFitTransform(naturalSize: naturalSize, preferredTransform: transform, renderSize: renderSize)
                : TrailerOutputRenderer.aspectFillTransform(naturalSize: naturalSize, preferredTransform: transform, renderSize: renderSize,
                                                            offsetX: segment.offsetX, offsetY: segment.offsetY)), at: cursor)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: range.duration)
            instruction.layerInstructions = [layer]
            instruction.backgroundColor = UIColor.black.cgColor
            instructions.append(instruction)
            if let caption = segment.caption {
                captionWindows.append((caption, cursor.seconds, range.duration.seconds))
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }

        if let outputAudio, outputAudio.segments.isEmpty { composition.removeTrack(outputAudio) }

        var audioMix: AVMutableAudioMix?
        let keepsOriginalTrack = outputAudio.map { !$0.segments.isEmpty } ?? false
        if keepsOriginalTrack, let outputAudio, originalVolumes.contains(where: { $0.volume != 1 }) {
            let originalParameters = AVMutableAudioMixInputParameters(track: outputAudio)
            // Explicit spans prevent export from interpolating toward the next clip's gain.
            for entry in originalVolumes {
                originalParameters.setVolumeRamp(fromStartVolume: entry.volume, toEndVolume: entry.volume,
                                                 timeRange: entry.range)
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [originalParameters]
            audioMix = mix
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = instructions
        if !captionWindows.isEmpty {
            videoComposition.animationTool = Self.captionAnimationTool(captionWindows, renderSize: renderSize)
        }

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw TrailerError.exportUnavailable
        }
        session.videoComposition = videoComposition
        session.audioMix = audioMix
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false

        // Visible to `stop`/`suspend` while it runs; the cancellation handler also reaches
        // it when the task is cancelled by any other route.
        exporter = session
        defer { if exporter === session { exporter = nil } }
        nonisolated(unsafe) let cancelTarget = session
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            cancelTarget.cancelExport()
        }
        // A cancelled export reports its own error; it is always a cancellation here, never
        // a bad source.
        try Task.checkCancellation()
        guard session.status == .completed else {
            throw session.error ?? TrailerError.exportFailed
        }
        finished = true
    }

    /// 사진 한 장면의 정지 클립(같은 설정이면 캐시 재사용). 키프레임이 있는 사진은 자동 확대 움직임을 쓰지 않고
    /// 고정 구성만 구워 두므로 키프레임이 유일한 움직임이다(이중 적용 금지).
    private func stillClip(
        for segment: VideoTrailerScene, source: VideoTrailerSource, renderSize: CGSize, directory: URL,
        attemptFiles: inout [URL], imageClipCache: inout [String: URL]
    ) async throws -> URL {
        try await TrailerAdvancedComposer.photoClip(
            id: segment.id, length: segment.length, fitsFrame: segment.fitsFrame, offsetX: segment.offsetX,
            offsetY: segment.offsetY, hasKeyframes: !(segment.adjustments?.keyframes.isEmpty ?? true),
            source: source, renderSize: renderSize, directory: directory, cache: &imageClipCache, created: &attemptFiles)
    }

    /// 읽지 못하는 영상 장면을 좁게 찾는다: 장면마다 처음·가운데·끝 프레임만 확인한다(전체 재인코딩 없음).
    /// 취소·디스크·권한 같은 전역 오류는 소스 문제로 숨기지 않고 그대로 던진다.
    private func probeUnreadableScenes(_ selected: [VideoTrailerScene], sourceByID: [Int: VideoTrailerSource],
                                       excluding: Set<Int>) async throws -> [Int] {
        var bad: [Int] = []
        for (index, scene) in selected.enumerated() where !excluding.contains(index) {
            try Task.checkCancellation()
            guard let source = sourceByID[scene.sourceID], !source.isImage else { continue }
            for time in [scene.start, scene.start + scene.length / 2, max(scene.start, scene.start + scene.length - 0.1)] {
                if try await Self.extractStillImage(source: source, at: time) == nil { bad.append(index); break }
            }
        }
        return bad
    }

    /// 캐노니컬 합성으로 최종 영상을 한 번에 내보낸다. 정상 영상은 원래 URL 그대로 쓰고, 읽지 못하는 장면만 정지 화면으로 바꾼 뒤
    /// (원본 시간 → 대체 클립 지역시간 0 대응) 같은 전체 시간표로 다시 만든다. 한 번만 다시 시도한다.
    private func runAdvancedExport(
        selected: [VideoTrailerScene], cardClips: [TrailerRenderedClip], renderSize: CGSize,
        sourceByID: [Int: VideoTrailerSource], directory: URL, attemptFiles: inout [URL],
        imageClipCache: inout [String: URL], music: TrailerMusicSelection?,
        musicInput: (asset: AVURLAsset, track: AVAssetTrack, range: CMTimeRange)?,
        voices: [TrailerComposerVoice], voiceoverCount: Int, activity: [Int: AudioActivityEnvelope], textMark: MovieTextMark?,
        exportOutput: inout URL?
    ) async throws -> CMTime {
        guard voices.count == voiceoverCount else { throw TrailerError.voiceoverMissing }
        var replacementStills: [Int: URL] = [:]
        var skippedScenes = Set<Int>()
        var recoveryCache: [String: URL] = [:]
        for attempt in 0..<2 {
            try Task.checkCancellation()
            var clips: [TrailerComposerClip] = []
            func card(_ prefix: String, id: Int) async throws -> TrailerComposerClip? {
                guard let rendered = cardClips.first(where: { $0.url.lastPathComponent.hasPrefix(prefix) }) else { return nil }
                let length = try await AVURLAsset(url: rendered.url).load(.duration).seconds
                guard length.isFinite, length > 0 else { throw TrailerError.intermediateInvalid }
                var scene = VideoTrailerScene(id: id, start: 0, length: length)
                scene.sourceID = id
                return TrailerComposerClip(scene: scene, url: rendered.url, localStart: 0, isStill: true, hasSound: false, isCard: true)
            }
            if let intro = try await card("intro-card", id: -1) { clips.append(intro) }
            for (index, scene) in selected.enumerated() where !skippedScenes.contains(index) {
                guard let source = sourceByID[scene.sourceID] else { throw TrailerError.exportFailed }
                if source.isImage {
                    let url = try await stillClip(for: scene, source: source, renderSize: renderSize, directory: directory,
                                                  attemptFiles: &attemptFiles, imageClipCache: &imageClipCache)
                    clips.append(TrailerComposerClip(scene: scene, url: url, localStart: 0, isStill: true, hasSound: false))
                } else if let still = replacementStills[index] {
                    clips.append(TrailerComposerClip(scene: scene, url: still, localStart: 0, isStill: true, hasSound: false))
                } else {
                    clips.append(TrailerComposerClip(scene: scene, url: source.url, localStart: scene.start, isStill: false, hasSound: true))
                }
            }
            guard clips.contains(where: { !$0.isCard }) else { throw TrailerError.noUsableSources }
            if let outro = try await card("outro-card", id: -2) { clips.append(outro) }

            let output = directory.appendingPathComponent("trailer-\(UUID().uuidString).mp4")
            exportOutput = output
            do {
                let composed = try await TrailerAdvancedComposer.build(
                    clips: clips, renderSize: renderSize,
                    music: musicInput.map { TrailerComposerMusic(selection: music, track: $0.track, range: $0.range) },
                    voices: voices, activity: activity, textMark: textMark)
                guard FileManager.default.fileExists(atPath: directory.path) else { throw TrailerError.outputMissing }
                guard let session = AVAssetExportSession(asset: composed.composition, presetName: AVAssetExportPresetHighestQuality) else {
                    throw TrailerError.exportUnavailable
                }
                session.videoComposition = composed.videoComposition
                session.audioMix = composed.audioMix
                session.audioTimePitchAlgorithm = .spectral
                // 배속 소리의 시간 늘이기 지연이 끝에 남지 않도록 내보내는 길이를 합성의 최종 길이로 고정한다(미리보기와 같은 길이).
                session.timeRange = CMTimeRange(start: .zero, duration: composed.duration)
                session.outputURL = output
                session.outputFileType = .mp4
                session.shouldOptimizeForNetworkUse = true
                status = "클립 연결 \(selected.count)/\(selected.count)개 · 영상으로 저장 중"
                exporter = session
                exportProgress = 0
                let progressTask = Task {
                    while !Task.isCancelled {
                        exportProgress = min(0.99, Double(session.progress))
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
                nonisolated(unsafe) let cancelTarget = session
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        session.exportAsynchronously { continuation.resume() }
                    }
                } onCancel: {
                    cancelTarget.cancelExport()
                }
                progressTask.cancel()
                withExtendedLifetime(musicInput?.asset) { }
                try Task.checkCancellation()
                guard session.status == .completed else {
                    exporter = nil
                    exportProgress = nil
                    let failure = session.error ?? TrailerError.exportFailed
                    Self.logger.error("trailer advanced export failed: \(trailerErrorChain(failure), privacy: .public)")
                    throw failure
                }
                exporter = nil
                exportProgress = 1
                for card in cardClips { try? FileManager.default.removeItem(at: card.url) }
                return composed.duration
            } catch {
                exporter = nil
                try? FileManager.default.removeItem(at: output)
                exportOutput = nil
                guard attempt == 0, !selected.contains(where: { $0.followsMovieTime }), Self.isBisectableSourceFailure(error) else { throw error }
                status = "풀 수 없는 장면을 찾는 중…"
                let bad = try await probeUnreadableScenes(selected, sourceByID: sourceByID, excluding: skippedScenes)
                guard !bad.isEmpty else { throw error }
                for index in bad {
                    let scene = selected[index]
                    var jpegData: Data?
                    if let source = sourceByID[scene.sourceID] {
                        jpegData = try await Self.extractRepresentativeStill(source: source, scene: scene)?.jpegData(compressionQuality: 0.85)
                    }
                    guard let source = sourceByID[scene.sourceID], let jpeg = jpegData else {
                        // 직접 편집으로 반드시 들어가야 하는 장면은 복구가 끝내 안 되면 조용히 빼지 않고 오류로 알린다(프로젝트·원본은 그대로).
                        if scene.keepsInclusion { throw TrailerError.manualSceneUnreadable }
                        skippedScenes.insert(index)
                        if skippedSourceIDs.insert(scene.sourceID).inserted { skippedCount += 1 }
                        continue
                    }
                    let stillURL = directory.appendingPathComponent("recovered-still-\(index)-\(UUID().uuidString).jpg")
                    attemptFiles.append(stillURL)
                    try jpeg.write(to: stillURL)
                    let stand = VideoTrailerSource(
                        id: source.id, name: source.name, url: stillURL, plan: source.plan, isImage: true,
                        contentTypeIdentifier: "public.jpeg", captureDate: source.captureDate,
                        imageDurationRatio: source.imageDurationRatio,
                        imageDurationPolicyVersion: source.imageDurationPolicyVersion, isImportant: source.isImportant)
                    replacementStills[index] = try await stillClip(for: scene, source: stand, renderSize: renderSize, directory: directory,
                                                                   attemptFiles: &attemptFiles, imageClipCache: &recoveryCache)
                    recoveredCount += 1
                }
            }
        }
        throw TrailerError.exportFailed
    }

    private func recoverFailedGroup(
        scenes: [VideoTrailerScene],
        renderSize: CGSize,
        generationSeed: Int,
        sourceByID: [Int: VideoTrailerSource],
        directory: URL,
        intermediateFiles: inout [URL],
        attemptFiles: inout [URL],
        imageClipCache: inout [String: URL]
    ) async throws -> [TrailerRenderedClip] {
        try Task.checkCancellation()
        guard !scenes.isEmpty else { return [] }

        if scenes.count > 1 {
            let mid = scenes.count / 2
            let leftScenes = Array(scenes[0..<mid])
            let rightScenes = Array(scenes[mid..<scenes.count])

            var leftClips: [TrailerRenderedClip] = []
            let leftURL = directory.appendingPathComponent("chunk-left-\(UUID().uuidString).mp4")
            do {
                try await renderSceneGroup(
                    scenes: leftScenes,
                    renderSize: renderSize,
                    outputURL: leftURL,
                    generationSeed: generationSeed,
                    sourceByID: sourceByID,
                    directory: directory,
                    attemptFiles: &attemptFiles,
                    imageClipCache: &imageClipCache
                )
                leftClips = [TrailerRenderedClip(url: leftURL, scenes: leftScenes, hasOriginalSound: true)]
                intermediateFiles.append(leftURL)
            } catch {
                guard Self.isBisectableSourceFailure(error) else { throw error }
                leftClips = try await recoverFailedGroup(
                    scenes: leftScenes,
                    renderSize: renderSize,
                    generationSeed: generationSeed,
                    sourceByID: sourceByID,
                    directory: directory,
                    intermediateFiles: &intermediateFiles,
                    attemptFiles: &attemptFiles,
                    imageClipCache: &imageClipCache
                )
            }

            var rightClips: [TrailerRenderedClip] = []
            let rightURL = directory.appendingPathComponent("chunk-right-\(UUID().uuidString).mp4")
            do {
                try await renderSceneGroup(
                    scenes: rightScenes,
                    renderSize: renderSize,
                    outputURL: rightURL,
                    generationSeed: generationSeed,
                    sourceByID: sourceByID,
                    directory: directory,
                    attemptFiles: &attemptFiles,
                    imageClipCache: &imageClipCache
                )
                rightClips = [TrailerRenderedClip(url: rightURL, scenes: rightScenes, hasOriginalSound: true)]
                intermediateFiles.append(rightURL)
            } catch {
                guard Self.isBisectableSourceFailure(error) else { throw error }
                rightClips = try await recoverFailedGroup(
                    scenes: rightScenes,
                    renderSize: renderSize,
                    generationSeed: generationSeed,
                    sourceByID: sourceByID,
                    directory: directory,
                    intermediateFiles: &intermediateFiles,
                    attemptFiles: &attemptFiles,
                    imageClipCache: &imageClipCache
                )
            }

            return leftClips + rightClips
        }

        // Singleton offending item isolation
        let singleton = scenes[0]
        guard let source = sourceByID[singleton.sourceID] else {
            if singleton.keepsInclusion { throw TrailerError.manualSceneUnreadable }
            if skippedSourceIDs.insert(singleton.sourceID).inserted { skippedCount += 1 }
            return []
        }

        Self.logger.notice("trailer isolating singleton source \(source.id, privacy: .public) scene \(singleton.id, privacy: .public)")

        if let stillImage = try await Self.extractRepresentativeStill(source: source, scene: singleton),
           let jpegData = stillImage.jpegData(compressionQuality: 0.85) {
            let stillURL = directory.appendingPathComponent("recovered-still-\(singleton.id)-\(UUID().uuidString).jpg")
            let recoveredClipURL = directory.appendingPathComponent("recovered-chunk-\(singleton.id)-\(UUID().uuidString).mp4")
            // Registered before they are written, so a failure part-way still removes them.
            attemptFiles.append(stillURL)
            do {
                try Task.checkCancellation()
                try jpegData.write(to: stillURL)
                let recoveredSource = VideoTrailerSource(
                    id: source.id,
                    name: source.name,
                    url: stillURL,
                    plan: source.plan,
                    isImage: true,
                    contentTypeIdentifier: "public.jpeg",
                    captureDate: source.captureDate,
                    imageDurationRatio: source.imageDurationRatio,
                    imageDurationPolicyVersion: source.imageDurationPolicyVersion,
                    isImportant: source.isImportant
                )
                // Only this one scene sees the still; the source keeps its own entry, so
                // other ranges of the same video are rendered from the video as before.
                var singletonSources = sourceByID
                singletonSources[source.id] = recoveredSource
                var singletonCache: [String: URL] = [:]
                try await renderSceneGroup(
                    scenes: [singleton],
                    renderSize: renderSize,
                    outputURL: recoveredClipURL,
                    generationSeed: generationSeed,
                    sourceByID: singletonSources,
                    directory: directory,
                    attemptFiles: &attemptFiles,
                    imageClipCache: &singletonCache
                )
                recoveredCount += 1
                intermediateFiles.append(recoveredClipURL)
                Self.logger.notice("trailer source \(source.id, privacy: .public) recovered as still clip")
                return [TrailerRenderedClip(url: recoveredClipURL, scenes: [singleton], hasOriginalSound: false)]
            } catch {
                try? FileManager.default.removeItem(at: stillURL)
                guard Self.isBisectableSourceFailure(error) else { throw error }
                Self.logger.error("trailer source \(source.id, privacy: .public) still render failed: \(trailerErrorChain(error), privacy: .public)")
            }
        }

        // A still that could not be extracted because the work was cancelled is not a skip.
        try Task.checkCancellation()
        // 직접 편집으로 반드시 들어가야 하는 장면은 복구가 끝내 안 되면 조용히 빼지 않고 오류로 알린다(프로젝트·원본은 그대로).
        if singleton.keepsInclusion { throw TrailerError.manualSceneUnreadable }
        Self.logger.error("trailer source \(source.id, privacy: .public) skipped: no safe still available")
        if skippedSourceIDs.insert(source.id).inserted { skippedCount += 1 }
        return []
    }

    /// 장면의 대표 정지 프레임. 시작 지점을 못 읽으면 같은 구간의 다른 시각(가운데·끝 근처·파일 앞부분)을 차례로 시도한다.
    nonisolated static func extractRepresentativeStill(source: VideoTrailerSource, scene: VideoTrailerScene) async throws -> UIImage? {
        let times = [scene.start, scene.start + scene.length / 2, max(scene.start, scene.start + scene.length - 0.1), 0, max(0, source.duration / 2)]
        for time in times {
            try Task.checkCancellation()
            if let image = try await extractStillImage(source: source, at: time) { return image }
        }
        return nil
    }

    /// 60% of the final render size for the temporary Ken Burns photo clip, kept even
    /// and at least 2px per side so the encoder and composition transform stay well-formed.
    static func photoRenderSize(for renderSize: CGSize) -> CGSize {
        func scaled(_ value: CGFloat) -> CGFloat {
            max(2, (value * 0.6 / 2).rounded() * 2)
        }
        return CGSize(width: scaled(renderSize.width), height: scaled(renderSize.height))
    }

    deinit {
        // Only this model's own workspace folder is ever removed here; originals and
        // the download cache are never touched. A running task retains the model, so
        // this cannot run while an export is in flight.
        let hadWorkspace = directory.map { FileManager.default.fileExists(atPath: $0.path) ? 1 : 0 } ?? -1
        let identity = self.identity
        Self.logger.notice("trailer model \(identity, privacy: .public) released: workspace \(hadWorkspace, privacy: .public)")
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// The plan rules the next generation uses; nothing staged or exported changes.
    func useMode(_ next: VideoTrailerMode) {
        guard !isBusy else { return }
        mode = next
    }

    /// Runs the real highlight analysis (video sound peaks, photo scene lengths) for staged
    /// sources that have none yet, then reports whether it had anything to do. Cancelled by
    /// `stop`/`suspend` like any other work, and `done` is not called then.
    func analyzeHighlights(done: @escaping (Bool) -> Void) {
        guard !isBusy else { return }
        let pending = sources.filter { !$0.isImage && !highlightAnalyzedIDs.contains($0.id) }
        let needsPhotos = !photoDurationsAnalyzed && sources.contains(where: \.isImage)
        guard !pending.isEmpty || needsPhotos else { mode = .trailer; done(false); return }
        isBusy = true
        error = nil
        task = Task {
            defer { isBusy = false; isSuspending = false; task = nil }
            do {
                for (position, source) in pending.enumerated() {
                    status = "\(position + 1)/\(pending.count) · 한양이 장면을 고르는 중…"
                    let buckets = max(192, min(2048, Int(min(1024, source.duration) * 2)))
                    let analysis = try await AudioAnalysisService.analyze(url: source.url, bucketCount: buckets)
                    try Task.checkCancellation()
                    if let index = sources.firstIndex(where: { $0.id == source.id }) {
                        sources[index] = VideoTrailerSource(id: source.id, name: source.name, url: source.url,
                            plan: VideoTrailerPlan(analysis: analysis, duration: source.duration),
                            isImage: false, contentTypeIdentifier: source.contentTypeIdentifier,
                            captureDate: source.captureDate, imageDurationRatio: source.imageDurationRatio,
                            imageDurationPolicyVersion: source.imageDurationPolicyVersion,
                            isImportant: source.isImportant, livePhotoID: source.livePhotoID, livePhotoChoice: source.livePhotoChoice, photoGroup: source.photoGroup)
                    }
                    highlightAnalyzedIDs.insert(source.id)
                }
                if needsPhotos {
                    status = "사진을 준비하는 중…"
                    try await applyPhotoDurationRatios()
                    photoDurationsAnalyzed = true
                }
                try Task.checkCancellation()
                status = "영상 편집에서 만들기를 누르면 예고편을 만듭니다."
                mode = .trailer
                done(true)
            } catch is CancellationError {
                if !isSuspending { cleanup(reason: "cancelled during analysis") }
            } catch {
                Self.logger.error("trailer highlight analysis failed: \(trailerErrorChain(error), privacy: .public)")
                self.error = "한양이 장면을 고르지 못했습니다. 다시 시도해 주세요."
            }
        }
    }

    /// Without `generate` this only stages what is not staged yet and stops before any
    /// clip is joined; the video itself is made only on the user's explicit request.
    func start(items: [RemoteFileItem], service: any RemoteFileService, mode: VideoTrailerMode = .trailer,
               generate: Bool = false, sourceOrder: [Int]? = nil, total: Double? = nil,
               clipLength: Double? = nil, aspectRatio: OutputAspectRatio? = nil,
               music: TrailerMusicSelection? = nil, keepsInputOrder: Bool = false,
               manualScenes: [TrailerEditScene]? = nil, draftSources: [VideoTrailerSource]? = nil,
               revision: TrailerOutputRevision? = nil,
               introCard: TrailerTitleCard? = nil,
               outroCard: TrailerTitleCard? = nil,
               voiceovers: [TrailerVoiceoverTake] = [], textMark: MovieTextMark? = nil, onGenerated: (() -> Void)? = nil) {
        guard !isBusy, !items.isEmpty else { return }
        // 값 복사: 렌더가 도는 동안 편집이 바뀌어도 이번 렌더는 시작 때의 해설·사본만 쓴다.
        let voiceURLs = voiceFiles
        let total = total.map { $0.isFinite ? min(VideoTrailerBatchPlan.maximumRequestedDuration, max(1, $0)) : 1 }
        self.mode = mode
        isAwaitingSettings = false
        let runID = UUID()
        self.runID = runID
        renderingRevision = generate ? revision : nil
        renderPlan = []
        if let sourceOrder {
            // A thumbnail removed in the adjustment sheet leaves this trailer for good:
            // drop it from the active source list (and its staged copy, which is this
            // run's own file) so the retained subset is what gets ordered and planned.
            let kept = Set(sourceOrder)
            let dropped = sources.filter { !kept.contains($0.id) }
            removedSourceIDs.formUnion(dropped.map(\.id))
            sources.removeAll { !kept.contains($0.id) }
            for source in dropped { try? FileManager.default.removeItem(at: source.url) }
        }
        isBusy = true
        error = nil
        exportProgress = nil
        joinProgress = nil
        task = Task {
            // Fresh per generation so repeated regenerates of the same scenes don't
            // reproduce the exact same zoom direction/focal point every time; the
            // per-clip seed derived from it still stays fixed for the whole clip.
            let generationSeed = Int.random(in: Int.min...Int.max)
            var generated = false
            let activityID = UUID()
            awakeActivityID = activityID
            ScreenAwakeController.shared.beginActivity(activityID)
            defer {
                ScreenAwakeController.shared.finishActivity(activityID)
                awakeActivityID = nil
                exportProgress = nil
                joinProgress = nil
                isBusy = false
                isSuspending = false
                task = nil
                if self.runID == runID {
                    renderingRevision = nil
                    renderPlan = []
                    if generated, !Task.isCancelled { onGenerated?() }
                }
            }
            // Where the run stopped and what it was working on, for the failure log only.
            var stage = "download"
            var layout = ""
            var diagnostic = TrailerFailureDiagnostic(mode: mode == .mediaMusic ? "mediaMusic" : "trailer")
            var exportOutput: URL?
            // Photo clips rendered for the attempt in progress; never an input or an output.
            var attemptFiles: [URL] = []
            // Recoveries belong to one generation; they are counted afresh every time.
            recoveredCount = 0
            do {
                if directory == nil {
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent("NasFinderTrailer-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    directory = folder
                    skippedCount = 0
                    recoveredCount = 0
                    skippedSourceIDs = []
                    Self.logger.notice("trailer model \(self.identity, privacy: .public) workspace created: items \(items.count, privacy: .public)")
                }
                guard let directory else { throw TrailerError.exportFailed }
                for (index, item) in items.enumerated()
                where !sources.contains(where: { $0.id == index }) && !removedSourceIDs.contains(index)
                    && !skippedSourceIDs.contains(index) {
                    status = "\(index + 1)/\(items.count) · \(item.isImage ? "사진을 받는 중…" : "영상을 받는 중…")"
                    await DownloadCache.shared.protect(item)
                    let staged: URL
                    do {
                        let downloaded = try await service.download(item)
                        try Task.checkCancellation()
                        staged = directory.appendingPathComponent("source-\(UUID().uuidString)")
                            .appendingPathExtension(downloaded.pathExtension)
                        try await Task.detached(priority: .userInitiated) {
                            try FileManager.default.copyItem(at: downloaded, to: staged)
                        }.value
                        try Task.checkCancellation()
                    } catch {
                        await DownloadCache.shared.release(item)
                        throw error
                    }
                    await DownloadCache.shared.release(item)
                    let livePhotoID = item.connectionID == LocalPhotoLibraryFileService.connectionID
                        ? TrailerLivePhotoControl.verifiedIdentifier(item.path) : nil
                    var step = item.isImage ? "photo-decode" : "probe"
                    do {
                        if item.isImage {
                            _ = try VideoTrailerImageClip.imageSize(at: staged)
                            let analysis = AudioAnalysisResult(waveform: [], peakTime: 0, highlightSource: .fallback)
                            let captureDate = Self.imageCaptureDate(at: staged) ?? item.modifiedAt
                            sources.append(VideoTrailerSource(id: index, name: item.name, url: staged,
                                plan: VideoTrailerPlan(analysis: analysis, duration: trailerImageNominalDuration),
                                isImage: true, contentTypeIdentifier: item.contentTypeIdentifier, captureDate: captureDate,
                                livePhotoID: livePhotoID))
                            continue
                        }
                        let asset = AVURLAsset(url: staged)
                        let duration = try await asset.load(.duration).seconds
                        // The export validates every composition track before rendering, so a
                        // video this device cannot decode would fail the whole trailer there.
                        guard duration.isFinite, duration > 0,
                              let videoTrack = try await asset.loadTracks(withMediaType: .video).first,
                              try await videoTrack.load(.isDecodable) else {
                            throw MediaError.videoTrackUnavailable
                        }
                        let analysis: AudioAnalysisResult
                        if mode == .mediaMusic {
                            // Whole videos are used as they are, so no scene is picked here.
                            analysis = AudioAnalysisResult(waveform: [], peakTime: 0, highlightSource: .fallback)
                        } else {
                            status = "\(index + 1)/\(items.count) · 한양이 장면을 고르는 중…"
                            step = "audio-analysis"
                            let buckets = max(192, min(2048, Int(min(1024, duration) * 2)))
                            analysis = try await AudioAnalysisService.analyze(url: staged, bucketCount: buckets)
                            try Task.checkCancellation()
                            highlightAnalyzedIDs.insert(index)
                        }
                        let captureDate = (try? await asset.load(.creationDate))?.dateValue ?? item.modifiedAt
                        sources.append(VideoTrailerSource(id: index, name: item.name, url: staged,
                            plan: VideoTrailerPlan(analysis: analysis, duration: duration), captureDate: captureDate,
                            livePhotoID: livePhotoID))
                    } catch is CancellationError {
                        try? FileManager.default.removeItem(at: staged)
                        throw CancellationError()
                    } catch {
                        // Decode/track validation failed for this one item only; skip it and
                        // keep processing the rest of the batch instead of aborting everything.
                        try? FileManager.default.removeItem(at: staged)
                        skippedCount += 1
                        skippedSourceIDs.insert(index)
                        Self.logger.error("trailer source \(index, privacy: .public) skipped at \(step, privacy: .public): \(trailerErrorChain(error), privacy: .public) type \(staged.pathExtension.lowercased(), privacy: .public)")
                    }
                }
                guard !sources.isEmpty else { throw TrailerError.noUsableSources }
                if mode == .trailer, !photoDurationsAnalyzed, sources.contains(where: \.isImage) {
                    stage = "photo-quality"
                    status = "사진을 준비하는 중…"
                    try await applyPhotoDurationRatios()
                }
                if mode == .trailer { photoDurationsAnalyzed = true }
                isStaged = true
                stage = "plan"
                if let draftSources {
                    sources = TrailerSceneEditor.reconcileSources(draftSources: draftSources, stagedSources: sources)
                }
                if let sourceOrder {
                    // The requested order is the exact retained subset: ids are sparse after
                    // unsupported skips and removals, so only membership and uniqueness matter.
                    let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
                    guard Set(sourceOrder).count == sourceOrder.count else { throw TrailerError.exportFailed }
                    let ordered = sourceOrder.compactMap { byID[$0] }
                    guard ordered.count == sourceOrder.count, !ordered.isEmpty else {
                        Self.logger.error("trailer model \(self.identity, privacy: .public) order mismatch: requested \(sourceOrder.count, privacy: .public) available \(ordered.count, privacy: .public) staged \(self.sources.count, privacy: .public)")
                        throw TrailerError.exportFailed
                    }
                    sources = ordered
                } else if draftSources == nil {
                    // 새/가져온 프로젝트의 기본 순서는 촬영순(chronological)이다.
                    // 진행 중 재료 추가(keepsInputOrder)일 때만 기존 추가 인덱스를 유지해 끝에 붙인다.
                    if keepsInputOrder {
                        sources.sort { $0.id < $1.id }
                    } else {
                        sources = VideoTrailerSourceOrder.chronological(sources)
                    }
                }
                if !generate || (mode == .mediaMusic && music == nil) {
                    status = mode == .mediaMusic ? "음악을 고르면 영상을 만듭니다."
                        : "예고편 조절에서 만들기를 누르면 예고편을 만듭니다."
                    isAwaitingSettings = true
                    return
                }
                // The asset is held here on purpose: a track only refers to its asset
                // weakly, and this one is used again long after it was loaded.
                var musicInput: (asset: AVURLAsset, track: AVAssetTrack, range: CMTimeRange)?
                if let music {
                    stage = "music"
                    status = "음악을 확인하는 중…"
                    do {
                        let snapshot: URL
                        if let existing = musicSnapshots[music.recordID], FileManager.default.fileExists(atPath: existing.path) {
                            snapshot = existing
                        } else {
                            let original = music.url
                            let copy = directory.appendingPathComponent("music-\(UUID().uuidString)")
                                .appendingPathExtension(original.pathExtension)
                            try await Task.detached(priority: .userInitiated) {
                                try FileManager.default.copyItem(at: original, to: copy)
                            }.value
                            try Task.checkCancellation()
                            musicSnapshots[music.recordID] = copy
                            snapshot = copy
                        }
                        // Recognized as audio by name is not enough: the track must actually
                        // decode here and report a real length.
                        // Precise timing, as AVFoundation asks for an asset that goes into a
                        // composition: without it a format with no sample table (MP3) may
                        // report an estimated range, and that range is what gets inserted.
                        let musicAsset = AVURLAsset(url: snapshot, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                        guard let track = try await musicAsset.loadTracks(withMediaType: .audio).first,
                              try await track.load(.isDecodable) else { throw TrailerMusicError.unreadable }
                        let range = try await track.load(.timeRange)
                        // Identifiers for the failure record only; not being able to read
                        // them does not make the music unusable.
                        let formatID = (try? await track.load(.formatDescriptions))?.first
                            .map { trailerFourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? ""
                        let fileExtension = String(snapshot.pathExtension.lowercased()
                            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(8))
                        diagnostic.music = TrailerFailureDiagnostic.Music(fileExtension: fileExtension, formatID: formatID,
                            naturalTimeScale: (try? await track.load(.naturalTimeScale)) ?? 0,
                            rangeStartValue: range.start.value, rangeStartTimescale: range.start.timescale,
                            rangeDurationValue: range.duration.value, rangeDurationTimescale: range.duration.timescale,
                            policy: music.policy == .fitMusic && music.fitCount > 1
                                ? "\(music.policy.rawValue) x\(music.fitCount)" : music.policy.rawValue)
                        try TrailerMusic.validate(duration: range.duration.seconds)
                        musicInput = (musicAsset, track, range)
                    } catch let error as TrailerMusicError {
                        throw error
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        Self.logger.error("trailer music unusable: \(trailerErrorChain(error), privacy: .public)")
                        diagnostic.wrappedErrorChain = trailerErrorChain(error)
                        throw TrailerMusicError.unreadable
                    }
                }
                var selected: [VideoTrailerScene] = []
                var baseSelected: [VideoTrailerScene] = []
                var cursor = CMTime.zero
                // Every pass either exports or excludes at least one source that failed an
                stage = "plan"
                // `manualScenes` is a value copy taken when this render began, so edits made
                // while it runs only affect the next one.
                baseSelected = TrailerPreparedPlan.base(mode: mode, sources: sources, total: total,
                    clipLength: clipLength ?? recommendedClipLength, manual: manualScenes)
                guard !baseSelected.isEmpty else { throw TrailerError.exportFailed }
                // 미리보기(`scenes(...)`)와 같은 규칙으로 판단해 두 계획이 어긋나지 않게 한다.
                if music?.policy == .fitMusic, TrailerSceneEditor.keepsManualScenesAsIs(manualScenes) {
                    // 직접 편집한 흔적이 있으면 미리보기와 같은 최종 목록 그대로 쓴다. 자르거나 반복하거나 다시 길이를 정하지 않고,
                    // 음악은 아래 `insertPieces`가 영상 끝(`finalCursor`)까지 이어 붙이거나 거기서 멈춘다(영상이 음악보다 짧거나 길어도 실패가 아니다).
                    selected = baseSelected
                } else if let music, let musicInput, music.policy == .fitMusic {
                    // 시작/끝 카드가 켜져 있으면 카드 길이를 음악 예산에서 공제
                    let cardsDuration = (introCard?.isEnabled == true ? introCard!.duration : 0)
                        + (outroCard?.isEnabled == true ? outroCard!.duration : 0)
                    let totalMusicDuration = musicInput.range.duration.seconds * Double(max(1, music.fitCount))
                    guard totalMusicDuration - cardsDuration >= 0.5 else {
                        throw TrailerMusicError.cardsExceedMusic
                    }
                    let bodyTarget = totalMusicDuration - cardsDuration
                    guard let fitted = VideoTrailerBatchPlan.fitted(baseSelected, to: bodyTarget) else {
                        throw TrailerMusicError.tooManyRepeats
                    }
                    selected = fitted
                } else {
                    selected = baseSelected
                }
                    if musicInput != nil {
                        // Reads each video's own decoded sound on this device, only to know
                        // where it is audible; this is not scene picking.
                        stage = "audio-activity"
                        let unmeasured = sources.filter { source in
                            !source.isImage && activityBySourceID[source.id] == nil
                                && selected.contains { $0.sourceID == source.id }
                        }
                        for (index, source) in unmeasured.enumerated() {
                            status = "원본 소리를 확인하는 중 · \(index + 1)/\(unmeasured.count)개"
                            do {
                                activityBySourceID[source.id] = try await AudioAnalysisService.activityEnvelope(url: source.url)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                // Left unmeasured: its sound then counts as audible throughout.
                                Self.logger.error("trailer source \(source.id, privacy: .public) sound not measured: \(trailerErrorChain(error), privacy: .public)")
                            }
                            try Task.checkCancellation()
                        }
                    }
                let currentSourceByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
                var renderSize = aspectRatio?.renderSize
                if renderSize == nil,
                   let firstVideo = selected.lazy.compactMap({ currentSourceByID[$0.sourceID] }).first(where: { !$0.isImage }) {
                    guard let size = try await trailerOrientedVideoSize(url: firstVideo.url) else { throw MediaError.videoTrackUnavailable }
                    renderSize = OutputAspectRatio.renderSize(for: size)
                }
                if renderSize == nil,
                   let firstImage = selected.lazy.compactMap({ currentSourceByID[$0.sourceID] }).first(where: { $0.isImage }) {
                    let imageSize = try VideoTrailerImageClip.imageSize(at: firstImage.url)
                    renderSize = OutputAspectRatio.renderSize(for: imageSize)
                }
                guard let renderSize else { throw TrailerError.exportUnavailable }

                // 배속·색·키프레임·디졸브·자막 큐 또는 음성 해설이 하나라도 있으면 청크를 따로 굽지 않고,
                // 정상/복구된 입력 전체에 한 번에 같은 시간표를 적용하는 캐노니컬 합성 경로를 쓴다.
                // Scene captions use the same timed bitmap compositor as the editor and personal text marks.
                let advancedRender = selected.contains { scene in
                    scene.followsMovieTime || scene.hasAdvancedEdits || scene.caption.map { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } == true
                } || !voiceovers.isEmpty || textMark != nil
                stage = "chunk-render"
                renderPlan = selected
                layout = "sources \(sources.count) skipped \(skippedCount) segments \(selected.count)"
                diagnostic.segments = selected.count

                var sceneChunks: [[VideoTrailerScene]] = []
                var chunkStart = 0
                while !advancedRender && chunkStart < selected.count {
                    let chunkEnd = min(chunkStart + Self.maximumItemsPerComposition, selected.count)
                    sceneChunks.append(Array(selected[chunkStart..<chunkEnd]))
                    chunkStart = chunkEnd
                }

                var intermediateClips: [TrailerRenderedClip] = []
                var intermediateFiles: [URL] = []
                var imageClipCache: [String: URL] = [:]
                var processedScenesCount = 0
                joinProgress = (0, selected.count)
                status = "클립 연결 중 · 0/\(selected.count)개"

                for (chunkIndex, chunkScenes) in sceneChunks.enumerated() {
                    try Task.checkCancellation()
                    let chunkURL = directory.appendingPathComponent("chunk-\(chunkIndex)-\(UUID().uuidString).mp4")
                    do {
                        try await renderSceneGroup(
                            scenes: chunkScenes,
                            renderSize: renderSize,
                            outputURL: chunkURL,
                            generationSeed: generationSeed,
                            sourceByID: currentSourceByID,
                            directory: directory,
                            attemptFiles: &attemptFiles,
                            imageClipCache: &imageClipCache
                        )
                        intermediateClips.append(TrailerRenderedClip(url: chunkURL, scenes: chunkScenes, hasOriginalSound: true))
                        intermediateFiles.append(chunkURL)
                        processedScenesCount += chunkScenes.count
                        joinProgress = (processedScenesCount, selected.count)
                        status = "클립 연결 중 · \(processedScenesCount)/\(selected.count)개"
                    } catch {
                        guard Self.isBisectableSourceFailure(error) else { throw error }
                        status = "풀 수 없는 장면을 찾는 중…"
                        let recovered = try await recoverFailedGroup(
                            scenes: chunkScenes,
                            renderSize: renderSize,
                            generationSeed: generationSeed,
                            sourceByID: currentSourceByID,
                            directory: directory,
                            intermediateFiles: &intermediateFiles,
                            attemptFiles: &attemptFiles,
                            imageClipCache: &imageClipCache
                        )
                        guard !recovered.isEmpty else {
                            processedScenesCount += chunkScenes.count
                            joinProgress = (processedScenesCount, selected.count)
                            continue
                        }
                        intermediateClips.append(contentsOf: recovered)
                        processedScenesCount += chunkScenes.count
                        joinProgress = (processedScenesCount, selected.count)
                        status = "클립 연결 중 · \(processedScenesCount)/\(selected.count)개"
                    }
                }

                guard advancedRender || !intermediateClips.isEmpty else { throw TrailerError.noUsableSources }

                // 카드가 들어가기 전, 실제로 렌더된 본편 장면 (카드 클립은 scenes가 비어 있다)
                let actualBodyScenes = advancedRender ? selected : intermediateClips.flatMap(\.scenes)
                let cardTypography = TrailerTitleCardRenderer.bodyTypography(from: selected.map(\.caption))

                // 시작 화면 타이틀 카드 클립 생성 및 맨 앞 삽입
                if let intro = introCard, intro.isEnabled, intro.duration > 0 {
                    let introURL = directory.appendingPathComponent("intro-card-\(UUID().uuidString).mov")
                    let firstScene = actualBodyScenes.first
                    let firstSrc = firstScene.flatMap { currentSourceByID[$0.sourceID] }
                    let firstThumb: UIImage?
                    if let firstSrc, let firstScene {
                        let t = firstSrc.isImage ? 0.0 : firstScene.start
                        firstThumb = try? await Self.extractStillImage(source: firstSrc, at: t, maxPixelSize: 1920)
                    } else {
                        firstThumb = nil
                    }
                    // 고른 프로젝트 사진 또는 비디오 스틸이 있으면 그 이미지를, 없거나 읽지 못하면 기존 첫/마지막 장면을 배경으로 쓴다.
                    var introBackground = firstThumb
                    if intro.usesFirstOrLastImage, let bgID = intro.backgroundSourceID,
                       let bgSource = currentSourceByID[bgID] {
                        let ts = intro.backgroundTimestamp ?? 0.0
                        let clampedTime = max(0.0, bgSource.duration > 0 ? min(ts, bgSource.duration - 0.05) : 0.0)
                        if let stillImage = try? await Self.extractStillImage(source: bgSource, at: bgSource.isImage ? 0 : clampedTime, maxPixelSize: 1920) {
                            introBackground = stillImage
                        }
                    }
                    if let cardImage = TrailerTitleCardRenderer.renderCardImage(card: intro, sourceImage: introBackground, renderSize: renderSize, bodyTypography: cardTypography) {
                        let tempCardImgURL = directory.appendingPathComponent("intro-img-\(UUID().uuidString).png")
                        if let pngData = cardImage.pngData() {
                            try pngData.write(to: tempCardImgURL)
                            attemptFiles.append(tempCardImgURL)
                            let introDuration = intro.duration
                            let introFraming = VideoTrailerImageClip.Framing(fitsFrame: true, offsetX: 0, offsetY: 0)
                            let renderTask = Task.detached(priority: .userInitiated) {
                                try Task.checkCancellation()
                                try VideoTrailerImageClip.render(
                                    imageURL: tempCardImgURL,
                                    duration: introDuration,
                                    renderSize: renderSize,
                                    outputURL: introURL,
                                    seed: 1,
                                    framing: introFraming
                                )
                            }
                            do {
                                try await withTaskCancellationHandler {
                                    try await renderTask.value
                                } onCancel: {
                                    renderTask.cancel()
                                }
                            } catch {
                                try? FileManager.default.removeItem(at: tempCardImgURL)
                                try? FileManager.default.removeItem(at: introURL)
                                throw error
                            }
                            try? FileManager.default.removeItem(at: tempCardImgURL)
                            intermediateClips.insert(TrailerRenderedClip(url: introURL, scenes: [], hasOriginalSound: false), at: 0)
                            intermediateFiles.append(introURL)
                            attemptFiles.append(introURL)
                        }
                    }
                }

                // 마지막 화면 타이틀 카드 클립 생성 및 맨 뒤 삽입
                if let outro = outroCard, outro.isEnabled, outro.duration > 0 {
                    let outroURL = directory.appendingPathComponent("outro-card-\(UUID().uuidString).mov")
                    let lastScene = actualBodyScenes.last
                    let lastSrc = lastScene.flatMap { currentSourceByID[$0.sourceID] }
                    let lastThumb: UIImage?
                    if let lastSrc, let lastScene {
                        let end = lastScene.start + lastScene.length
                        let t = lastSrc.isImage ? 0.0 : (end > 0.5 ? end - 0.5 : 0.0)
                        lastThumb = try? await Self.extractStillImage(source: lastSrc, at: t, maxPixelSize: 1920)
                    } else {
                        lastThumb = nil
                    }
                    // 고른 프로젝트 사진 또는 비디오 스틸이 있으면 그 이미지를, 없거나 읽지 못하면 기존 첫/마지막 장면을 배경으로 쓴다.
                    var outroBackground = lastThumb
                    if outro.usesFirstOrLastImage, let bgID = outro.backgroundSourceID,
                       let bgSource = currentSourceByID[bgID] {
                        let ts = outro.backgroundTimestamp ?? 0.0
                        let clampedTime = max(0.0, bgSource.duration > 0 ? min(ts, bgSource.duration - 0.05) : 0.0)
                        if let stillImage = try? await Self.extractStillImage(source: bgSource, at: bgSource.isImage ? 0 : clampedTime, maxPixelSize: 1920) {
                            outroBackground = stillImage
                        }
                    }
                    if let cardImage = TrailerTitleCardRenderer.renderCardImage(card: outro, sourceImage: outroBackground, renderSize: renderSize, bodyTypography: cardTypography) {
                        let tempCardImgURL = directory.appendingPathComponent("outro-img-\(UUID().uuidString).png")
                        if let pngData = cardImage.pngData() {
                            try pngData.write(to: tempCardImgURL)
                            attemptFiles.append(tempCardImgURL)
                            let outroDuration = outro.duration
                            let outroFraming = VideoTrailerImageClip.Framing(fitsFrame: true, offsetX: 0, offsetY: 0)
                            let renderTask = Task.detached(priority: .userInitiated) {
                                try Task.checkCancellation()
                                try VideoTrailerImageClip.render(
                                    imageURL: tempCardImgURL,
                                    duration: outroDuration,
                                    renderSize: renderSize,
                                    outputURL: outroURL,
                                    seed: 2,
                                    framing: outroFraming
                                )
                            }
                            do {
                                try await withTaskCancellationHandler {
                                    try await renderTask.value
                                } onCancel: {
                                    renderTask.cancel()
                                }
                            } catch {
                                try? FileManager.default.removeItem(at: tempCardImgURL)
                                try? FileManager.default.removeItem(at: outroURL)
                                throw error
                            }
                            try? FileManager.default.removeItem(at: tempCardImgURL)
                            intermediateClips.append(TrailerRenderedClip(url: outroURL, scenes: [], hasOriginalSound: false))
                            intermediateFiles.append(outroURL)
                            attemptFiles.append(outroURL)
                        }
                    }
                }

                if advancedRender {
                    stage = "compose-final"
                    cursor = try await runAdvancedExport(
                        selected: selected, cardClips: intermediateClips, renderSize: renderSize,
                        sourceByID: currentSourceByID, directory: directory, attemptFiles: &attemptFiles,
                        imageClipCache: &imageClipCache, music: music, musicInput: musicInput,
                        voices: voiceovers.filter { !$0.outsideMovie }.compactMap { take in
                            voiceURLs[take.stableID].map { TrailerComposerVoice(take: take, url: $0) } },
                        voiceoverCount: voiceovers.filter { !$0.outsideMovie }.count, activity: activityBySourceID, textMark: textMark, exportOutput: &exportOutput)
                    diagnostic.outputSeconds = cursor.seconds
                    layout += " advanced \(Int(renderSize.width))x\(Int(renderSize.height)) seconds \(Int(cursor.seconds))"
                } else {
                    stage = "compose-final"
                    let finalComposition = AVMutableComposition()
                    guard let finalVideoTrack = finalComposition.addMutableTrack(
                        withMediaType: .video,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    ) else {
                        throw TrailerError.exportUnavailable
                    }
                    let finalAudioTrack = finalComposition.addMutableTrack(
                        withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                    var finalCursor = CMTime.zero
                    var intermediateAssets: [AVURLAsset] = []
                    // Built from the scenes that really made it into the output, in order, so a
                    // skipped scene never shifts the ducking and a still stand-in has no sound.
                    var originalSound: [TrailerMusicDucking.Clip] = []

                    for rendered in intermediateClips {
                        try Task.checkCancellation()
                        let asset = AVURLAsset(url: rendered.url)
                        intermediateAssets.append(asset)
                        // These are this attempt's own intermediates: one that cannot be read is a
                        // failure to report, never a clip to drop quietly.
                        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                            throw TrailerError.intermediateInvalid
                        }
                        let loadedDuration = try await asset.load(.duration)
                        guard loadedDuration.isNumeric, loadedDuration.seconds.isFinite, loadedDuration.seconds > 0 else {
                            throw TrailerError.intermediateInvalid
                        }
                        // 본편 청크 mp4는 30fps 프레임 수로 올림되어 계획보다 최대 1프레임 길다. 그 꼬리를 그대로 이으면 청크마다 뒤 컷이
                        // 누적으로 늦어져 박자에서 벗어나므로, 청크 안 장면들의 계획 길이(1/600초 단위 합)까지만 잇는다. 카드 클립은 그대로.
                        let plannedBody = rendered.scenes.reduce(CMTime.zero) {
                            CMTimeAdd($0, CMTime(seconds: $1.length, preferredTimescale: 600))
                        }
                        let duration = rendered.scenes.isEmpty || plannedBody <= .zero ? loadedDuration : min(loadedDuration, plannedBody)
                        let timeRange = CMTimeRange(start: .zero, duration: duration)
                        try finalVideoTrack.insertTimeRange(timeRange, of: videoTrack, at: finalCursor)
                        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first,
                           try await audioTrack.load(.isDecodable),
                           let finalAudioTrack {
                            let audioRange = try await audioTrack.load(.timeRange)
                            let overlap = CMTimeRangeGetIntersection(timeRange, otherRange: audioRange)
                            if overlap.duration.seconds > 0 {
                                let audioStart = CMTimeAdd(finalCursor, CMTimeSubtract(overlap.start, timeRange.start))
                                try finalAudioTrack.insertTimeRange(overlap, of: audioTrack, at: audioStart)
                            }
                        }
                        if rendered.hasOriginalSound {
                            var sceneStart = finalCursor.seconds
                            for segment in rendered.scenes {
                                if let source = currentSourceByID[segment.sourceID], !source.isImage, !segment.muted {
                                    originalSound.append(TrailerMusicDucking.Clip(
                                        outputStart: sceneStart,
                                        sourceStart: segment.start,
                                        length: segment.length,
                                        envelope: activityBySourceID[source.id]
                                    ))
                                }
                                sceneStart += segment.length
                            }
                        }
                        finalCursor = CMTimeAdd(finalCursor, duration)
                    }

                    guard finalCursor.seconds > 0 else { throw TrailerError.noUsableSources }
                    cursor = finalCursor

                    if let finalAudioTrack, finalAudioTrack.segments.isEmpty {
                        finalComposition.removeTrack(finalAudioTrack)
                    }

                    var audioMix: AVMutableAudioMix?
                    if let musicInput {
                        stage = "music"
                        guard let musicTrack = finalComposition.addMutableTrack(
                            withMediaType: .audio,
                            preferredTrackID: kCMPersistentTrackID_Invalid
                        ) else {
                            throw TrailerError.exportUnavailable
                        }
                        let placed = try TrailerMusicMix.insertPieces(
                            into: musicTrack, source: musicInput.track, range: musicInput.range,
                            total: finalCursor, policy: music?.policy ?? .single)
                        let pieces = placed.pieces
                        diagnostic.music?.pieces = pieces
                        let built = TrailerMusicMix.audioMix(for: musicTrack, selection: music,
                                                             originalSound: originalSound, musicEnd: placed.end.seconds)
                        audioMix = built.mix
                        layout += " music \(pieces) ducked \(built.ramps)"
                        diagnostic.music?.ducked = built.ramps
                    }

                    let finalVideoComposition = AVMutableVideoComposition()
                    finalVideoComposition.renderSize = renderSize
                    finalVideoComposition.frameDuration = CMTime(value: 1, timescale: 30)
                    let instruction = AVMutableVideoCompositionInstruction()
                    instruction.timeRange = CMTimeRange(start: .zero, duration: finalCursor)
                    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: finalVideoTrack)
                    instruction.layerInstructions = [layerInstruction]
                    instruction.backgroundColor = UIColor.black.cgColor
                    finalVideoComposition.instructions = [instruction]

                    let output = directory.appendingPathComponent("trailer-\(UUID().uuidString).mp4")
                    stage = "export"
                    layout += " tracks \(finalComposition.tracks.count) render \(Int(renderSize.width))x\(Int(renderSize.height)) seconds \(Int(finalCursor.seconds))"
                    diagnostic.tracks = finalComposition.tracks.count
                    diagnostic.renderWidth = Int(renderSize.width)
                    diagnostic.renderHeight = Int(renderSize.height)
                    diagnostic.outputSeconds = finalCursor.seconds
                    exportOutput = output

                    guard FileManager.default.fileExists(atPath: directory.path) else { throw TrailerError.outputMissing }
                    Self.logger.notice("trailer model \(self.identity, privacy: .public) export start: \(layout, privacy: .public) app \(UIApplication.shared.applicationState.rawValue, privacy: .public)")

                    guard let session = AVAssetExportSession(
                        asset: finalComposition,
                        presetName: AVAssetExportPresetHighestQuality
                    ) else {
                        throw TrailerError.exportUnavailable
                    }
                    session.videoComposition = finalVideoComposition
                    session.audioMix = audioMix
                    session.outputURL = output
                    session.outputFileType = .mp4
                    session.shouldOptimizeForNetworkUse = true
                    status = "클립 연결 \(selected.count)/\(selected.count)개 · 영상으로 저장 중"
                    exporter = session
                    exportProgress = 0

                    let progressTask = Task {
                        while !Task.isCancelled {
                            exportProgress = min(0.99, Double(session.progress))
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                    }
                    nonisolated(unsafe) let cancelTarget = session
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            session.exportAsynchronously { continuation.resume() }
                        }
                    } onCancel: {
                        cancelTarget.cancelExport()
                    }
                    progressTask.cancel()
                    withExtendedLifetime(musicInput?.asset) { }
                    withExtendedLifetime(intermediateAssets) { }
                    try Task.checkCancellation()
                    guard session.status == .completed else {
                        exporter = nil
                        exportProgress = nil
                        let failure = session.error ?? TrailerError.exportFailed
                        Self.logger.error("trailer final export failed: \(trailerErrorChain(failure), privacy: .public)")
                        try? FileManager.default.removeItem(at: output)
                        exportOutput = nil
                        throw failure
                    }
                    exporter = nil
                    exportProgress = 1
                }
                for file in intermediateFiles { try? FileManager.default.removeItem(at: file) }
                guard let output = exportOutput else { throw TrailerError.exportFailed }
                Self.logger.notice("trailer model \(self.identity, privacy: .public) export completed: \(Self.workspaceState(directory: directory, output: output, sources: self.sources), privacy: .public)")
                stage = "verify"
                // A finished export whose file is no longer at its path cannot be opened at all
                // (AVFoundationErrorDomain -11800 / -17913); report that instead of a bare code.
                guard FileManager.default.fileExists(atPath: output.path) else { throw TrailerError.outputMissing }
                let outputAsset = AVURLAsset(url: output)
                guard try await outputAsset.load(.isPlayable) else { throw TrailerError.exportFailed }
                if let manualScenes, manualScenes.contains(where: { !$0.excluded && $0.chosenMovieTime == true }) {
                    guard selected.count == manualScenes.filter({ !$0.excluded }).count else { throw TrailerError.requestedVideoDurationMismatch }
                    let intro = introCard?.isEnabled == true ? introCard!.duration : 0
                    let outro = outroCard?.isEnabled == true ? outroCard!.duration : 0
                    let visual = intro + TrailerSceneEditor.outputBodyDuration(manualScenes, outroLength: outro) + outro
                    let expected = max(visual, voiceovers.compactMap(\.requiredOutputEnd).max() ?? 0)
                    guard let video = try await outputAsset.loadTracks(withMediaType: .video).first else {
                        throw TrailerError.requestedVideoDurationMismatch
                    }
                    // The video track is authoritative. AAC priming/padding can make
                    // the container look long enough even if its picture ends early.
                    let range = try await video.load(.timeRange)
                    let frame = 1.0 / 30 + 0.000001
                    guard range.isValid, range.duration.isNumeric,
                          abs(range.start.seconds) <= frame,
                          abs(range.duration.seconds - expected) <= frame,
                          abs(range.end.seconds - expected) <= frame else {
                        throw TrailerError.requestedVideoDurationMismatch
                    }
                }
                // Cancelled while verifying: nothing is published.
                try Task.checkCancellation()
                let workspace = Self.workspaceState(directory: directory, output: output, sources: sources)
                Self.logger.notice("trailer exported: \(layout, privacy: .public) \(workspace, privacy: .public)")
                guard SharedMediaAudioSession.activatePlayback() else { throw TrailerError.exportFailed }
                // A run that is no longer this model's current one never publishes: its file goes,
                // and whatever output is on screen stays as it is.
                guard self.runID == runID else {
                    try? FileManager.default.removeItem(at: output)
                    for file in attemptFiles { try? FileManager.default.removeItem(at: file) }
                    Self.logger.notice("trailer model \(self.identity, privacy: .public) superseded run discarded")
                    return
                }
                // The only place the session's output changes: the previous file keeps
                // playing until this verified one has replaced it, and is removed after.
                let previousOutput = outputURL
                outputURL = output
                isSaved = false
                savedFilename = nil
                // The edit state this run snapshotted when it began, never the one on screen now.
                outputRevision = revision
                generated = true
                outputName = TrailerNaming.outputFilename(mode: mode, generalMovie: generalMovie)
                self.aspectRatio = aspectRatio
                self.music = music
                scenes = selected
                baseScenes = baseSelected
                if let previousOutput { try? FileManager.default.removeItem(at: previousOutput) }
                for file in attemptFiles { try? FileManager.default.removeItem(at: file) }
                // A copy of music that is no longer the one in use is not needed again.
                for (recordID, snapshot) in musicSnapshots where recordID != music?.recordID {
                    try? FileManager.default.removeItem(at: snapshot)
                    musicSnapshots[recordID] = nil
                }
                let originalTotal = sources.reduce(0) { $0 + $1.duration }
                var countParts: [String] = []
                if recoveredCount > 0 { countParts.append("복구 \(recoveredCount)개") }
                if skippedCount > 0 { countParts.append("제외 \(skippedCount)개") }
                let countSuffix = countParts.isEmpty ? "" : " (\(countParts.joined(separator: ", ")))"
                status = mode == .mediaMusic
                    ? "영상 \(videoTrailerTime(cursor.seconds)) · \(selected.count)개 장면\(countSuffix)" + (music == nil ? "" : " · 음악 포함")
                    : "원본 \(videoTrailerTime(originalTotal)) → 예고편 \(videoTrailerTime(cursor.seconds)) · \(selected.count)개 클립\(countSuffix)"
                        + (music == nil ? "" : " · 음악 포함")
            } catch let error where isSuspending && (error is CancellationError || Task.isCancelled) {
                // Left mid-run without discarding: only this attempt's unfinished output and
                // photo clips go. The staged sources, the picked music's copy and an
                // earlier finished video all stay for when the editor is reopened.
                Self.logger.notice("trailer model \(self.identity, privacy: .public) suspended at \(stage, privacy: .public)")
                exporter = nil
                recoveredCount = 0
                if let exportOutput, exportOutput != outputURL { try? FileManager.default.removeItem(at: exportOutput) }
                for file in attemptFiles { try? FileManager.default.removeItem(at: file) }
                status = mode == .mediaMusic ? "음악을 고르면 영상을 만듭니다."
                    : "예고편 조절에서 만들기를 누르면 예고편을 만듭니다."
            } catch is CancellationError {
                cleanup(reason: "cancelled at \(stage)")
            } catch {
                let workspace = Self.workspaceState(directory: directory, output: exportOutput, sources: sources)
                Self.logger.error("trailer failed at \(stage, privacy: .public): \(trailerErrorChain(error), privacy: .public) \(layout, privacy: .public) \(workspace, privacy: .public)")
                diagnostic.stage = stage
                diagnostic.errorChain = trailerErrorChain(error)
                diagnostic.sources = sources.count
                diagnostic.skipped = skippedCount
                diagnostic.recovered = recoveredCount
                do {
                    try diagnostic.persist()
                } catch {
                    Self.logger.error("trailer failure record not written: \(trailerErrorChain(error), privacy: .public)")
                }
                // Only what this failed attempt made is removed. The output still on screen,
                // the staged sources and the music in PhoneHard are left as they are.
                if let exportOutput, exportOutput != outputURL { try? FileManager.default.removeItem(at: exportOutput) }
                for file in attemptFiles { try? FileManager.default.removeItem(at: file) }
                let keepsOutput = outputURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                // Staged copies that are gone make every retry fail the same way; drop this
                // workspace so the next attempt stages again from the untouched originals.
                // Never while an earlier output is still there to watch.
                if !keepsOutput, sources.contains(where: { !FileManager.default.fileExists(atPath: $0.url.path) }) {
                    let removed = removedSourceIDs
                    cleanup(reason: "staged copies missing")
                    removedSourceIDs = removed
                }
                // Own errors already say what happened; system errors are only identifiable by code.
                self.error = error is TrailerError || error is MediaError || error is TrailerMusicError
                    ? error.localizedDescription
                    : "\(error.localizedDescription) (\(trailerErrorChain(error)))"
            }
        }
    }

    // MARK: 프로젝트 저장·복원

    /// 렌더링이나 준비를 취소한다. 편집기는 열린 채 남고, 이번 시도가 만든 미완성 파일만 지워진다.
    func cancelCurrentWork() {
        guard task != nil, !isSaving else { return }
        suspend()
    }

    /// 가져오거나 녹음한 음성 파일을 이 세션 작업 폴더에 고유 이름의 사본으로 둔다. 원본은 읽기만 한다.
    /// 돌려주는 값은 프로젝트 안의 상대 경로(저장 때 이 사본이 그 자리로 복사된다).
    func stageVoiceover(copying url: URL, id: UUID) throws -> String {
        guard let directory else { throw TrailerError.outputMissing }
        let name = "voice-\(id.uuidString).\(url.pathExtension.isEmpty ? "m4a" : url.pathExtension.lowercased())"
        let destination = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.copyItem(at: url, to: destination)
        }
        voiceFiles[id] = destination
        return "media/" + name
    }

    var workDirectory: URL? { directory }

    /// 편집에서 빠진 음성 해설의 이 세션 사본만 지운다. 이미 저장된 프로젝트 사본은 건드리지 않는다.
    func releaseVoiceover(_ id: UUID) {
        guard let url = voiceFiles.removeValue(forKey: id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    func stagedMusicFile(_ music: TrailerMusicSelection) -> URL? {
        musicSnapshots[music.recordID].flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// 편집기 상태를 저장 가능한 값으로 만든다. 파일 복사는 저장소가 백그라운드에서 한다.
    func projectSnapshot(id: UUID, existing: TrailerProjectRecord?, mode: VideoTrailerMode,
                         outputMode: VideoTrailerMode?, draft: TrailerSettingsDraft, itemCount: Int,
                         selectedSceneID: Int?, showedSettings: Bool, isPrivate: Bool = false,
                         outputIsCurrent: Bool = true, createdAt: Date? = nil) -> TrailerProjectSnapshot {
        // 지난 편집으로 만든 영상은 편집본에 넣지 않는다. 다시 열었을 때 지금 결과처럼 보이면 안 된다.
        let keptOutput = outputIsCurrent ? outputURL : nil
        let kept = Set(draft.sources.map(\.id))
        let removedByDraft = Set(sources.map(\.id)).subtracting(kept)
        var staged: [Int: URL] = [:]
        let rows: [TrailerProjectRecord.Source] = draft.sources.map { source in
            staged[source.id] = source.url
            let analysis = source.plan.analysis
            return TrailerProjectRecord.Source(
                id: source.id, name: source.name, file: "", isImage: source.isImage, duration: source.duration,
                contentTypeIdentifier: source.contentTypeIdentifier, captureDate: source.captureDate,
                imageDurationRatio: source.imageDurationRatio, waveform: analysis.waveform,
                peakTime: analysis.peakTime, peakTimes: analysis.peakTimes,
                highlightSource: analysis.highlightSource.rawValue,
                audioAvailability: analysis.audioAvailability.rawValue,
                highlightAnalyzed: highlightAnalyzedIDs.contains(source.id),
                imageDurationPolicyVersion: source.imageDurationPolicyVersion,
                isImportant: source.isImportant,
                verifiedPeakTimes: unverifiedAnalysisIDs.contains(source.id) ? nil : analysis.verifiedPeakTimes,
                transientTimes: unverifiedAnalysisIDs.contains(source.id) ? nil : analysis.transientTimes,
                livePhotoID: source.livePhotoID, livePhotoChoice: source.livePhotoChoice, photoGroup: source.photoGroup)
        }
        var musicRow: TrailerProjectRecord.Music?
        var musicFile: URL?
        if let music = draft.music {
            musicFile = stagedMusicFile(music) ?? (FileManager.default.fileExists(atPath: music.url.path) ? music.url : nil)
            musicRow = TrailerProjectRecord.Music(recordID: music.recordID, name: music.name, file: "",
                duration: music.duration, policy: music.policy.rawValue, fitCount: music.fitCount, autoDuck: music.autoDuck,
                level: music.level, fadeIn: music.fadeIn, fadeOut: music.fadeOut)
        }
        let record = TrailerProjectRecord(
            id: id, customTitle: existing?.customTitle, generalMovie: generalMovie ? true : nil, mode: mode == .mediaMusic ? "mediaMusic" : "trailer",
            createdAt: existing?.createdAt ?? createdAt ?? Date(), updatedAt: Date(), revision: existing?.revision ?? 0,
            sources: rows, nextSourceID: itemCount, removedSourceIDs: Array(removedSourceIDs.union(removedByDraft)).sorted(),
            skippedSourceIDs: Array(skippedSourceIDs).sorted(), knownSourceIDs: Array(draft.knownIDs).sorted(),
            photosAnalyzed: photoDurationsAnalyzed, total: draft.total, clipLength: draft.clipLength,
            aspectRatio: draft.aspectRatio?.rawValue, music: musicRow, scenes: draft.scenes,
            nextSceneID: draft.nextSceneID, selectedSceneID: selectedSceneID,
            outputFile: nil, outputMode: keptOutput == nil ? nil : (outputMode ?? mode) == .mediaMusic ? "mediaMusic" : "trailer",
            showedSettings: showedSettings, linkedCollectionVideoIDs: existing?.linkedCollectionVideoIDs ?? [],
            isPrivate: (isPrivate || existing?.isPrivate == true) ? true : nil,
            batchCaption: draft.batchCaption,
            introCard: draft.introCard,
            outroCard: draft.outroCard,
            anchorsMigrated: true,
            budgetTarget: draft.budgetTarget,
            clipChoiceExplicit: draft.clipChoiceExplicit ? true : nil, projectSceneSeconds: draft.projectSceneSeconds,
            voiceovers: draft.voiceovers.isEmpty ? nil : draft.voiceovers, textMark: draft.textMark)
        // 저장 요청 시점의 임시 사본 위치를 값으로 고정한다. 저장 뒤에 편집이 바뀌어도 이 요청은 그대로 복사한다.
        var voiceStaged: [UUID: URL] = [:]
        for take in draft.voiceovers { if let url = voiceFiles[take.stableID] { voiceStaged[take.stableID] = url } }
        return TrailerProjectSnapshot(record: record, stagedFiles: staged, musicFile: musicFile,
                                      outputFile: keptOutput, voiceFiles: voiceStaged)
    }

    /// 저장된 프로젝트를 이 모델의 새 작업 폴더로 되살린다. 프로젝트 폴더의 파일은 읽기만 하고
    /// 모델은 자기 사본만 지우므로, 편집기에서 소스를 빼거나 다시 가져와도 저장된 사본은 그대로다.
    /// 저장본의 파일을 이 모델의 새 작업 폴더로 복사한다. 복사는 파일마다 메인 스레드 밖에서 하고
    /// 진행 상황을 `status`에 보여 준다. 저장된 프로젝트 폴더는 읽기만 하며, 취소되면 이번에 만든 작업 폴더만 지운다.
    /// 복사에 실패한 파일은 `failed`에 담겨 돌아오고, 상태 변경은 호출한 쪽(메인)에서 한다.
    func copyStoredFiles(record: TrailerProjectRecord, store: TrailerProjectStore) async -> TrailerRestoredFiles? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NasFinderTrailer-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var relatives = record.sources.map(\.file)
        if let music = record.music { relatives.append(music.file) }
        if let output = record.outputFile { relatives.append(output) }
        relatives.append(contentsOf: (record.voiceovers ?? []).map(\.relativeFile))
        var jobs: [(relative: String, origin: URL, destination: URL)] = []
        for relative in relatives where !relative.isEmpty {
            let destination = folder.appendingPathComponent((relative as NSString).lastPathComponent)
            if let origin = store.fileURL(relative, id: record.id), FileManager.default.fileExists(atPath: origin.path) {
                jobs.append((relative, origin, destination))
            }
        }
        var copies: [String: URL] = [:]
        var failed: [String] = []
        for (index, job) in jobs.enumerated() {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
            status = "저장된 파일을 불러오는 중 · \(index + 1)/\(jobs.count)"
            let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                do {
                    try? FileManager.default.removeItem(at: job.destination)
                    try FileManager.default.copyItem(at: job.origin, to: job.destination)
                    return true
                } catch {
                    try? FileManager.default.removeItem(at: job.destination)
                    return false
                }
            }.value
            if ok { copies[job.relative] = job.destination } else { failed.append((job.relative as NSString).lastPathComponent) }
        }
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        return TrailerRestoredFiles(folder: folder, copies: copies, failed: failed)
    }

    func adopt(record: TrailerProjectRecord, restored: TrailerRestoredFiles) -> TrailerSettingsDraft {
        let files = FileManager.default
        let folder = restored.folder
        directory = folder
        mode = record.mode == "mediaMusic" ? .mediaMusic : .trailer
        func bring(_ relative: String) -> URL {
            restored.copies[relative] ?? folder.appendingPathComponent((relative as NSString).lastPathComponent)
        }
        sources = record.sources.map { row in
            let analysis = AudioAnalysisResult(
                waveform: row.waveform, peakTime: row.peakTime, peakTimes: row.peakTimes,
                audioAvailability: ClipAudioAvailability(rawValue: row.audioAvailability) ?? .unknown,
                highlightSource: ClipHighlightSource(rawValue: row.highlightSource) ?? .fallback,
                verifiedPeakTimes: row.verifiedPeakTimes ?? [], transientTimes: row.transientTimes ?? [])
            return VideoTrailerSource(id: row.id, name: row.name, url: bring(row.file),
                plan: VideoTrailerPlan(analysis: analysis, duration: row.duration), isImage: row.isImage,
                contentTypeIdentifier: row.contentTypeIdentifier, captureDate: row.captureDate,
                imageDurationRatio: row.imageDurationRatio,
                imageDurationPolicyVersion: row.imageDurationPolicyVersion ?? 1,
                isImportant: row.isImportant ?? false, livePhotoID: row.livePhotoID, livePhotoChoice: row.livePhotoChoice, photoGroup: row.photoGroup)
        }
        highlightAnalyzedIDs = Set(record.sources.filter(\.highlightAnalyzed).map(\.id))
        unverifiedAnalysisIDs = record.mode == "mediaMusic" ? [] : Set(record.sources
            .filter { !$0.isImage && $0.duration > 0 && ($0.verifiedPeakTimes == nil || $0.transientTimes == nil) }.map(\.id))
        photoDurationsAnalyzed = record.photosAnalyzed
        removedSourceIDs = Set(record.removedSourceIDs)
        skippedSourceIDs = Set(record.skippedSourceIDs)
        skippedCount = skippedSourceIDs.count
        recoveredCount = 0
        isStaged = true
        var restoredMusic: TrailerMusicSelection?
        if let row = record.music {
            let copy = bring(row.file)
            musicSnapshots[row.recordID] = copy
            restoredMusic = TrailerMusicSelection(recordID: row.recordID, name: row.name, url: copy,
                duration: row.duration, policy: TrailerMusicPolicy(rawValue: row.policy) ?? .single,
                fitCount: row.fitCount, autoDuck: row.autoDuck, level: min(1, max(0, row.level ?? 1)),
                fadeIn: row.fadeIn ?? false, fadeOut: row.fadeOut ?? false)
        }
        let ratio = record.aspectRatio.flatMap(OutputAspectRatio.init(rawValue:))
        aspectRatio = ratio
        if let output = record.outputFile {
            let copy = bring(output)
            if files.fileExists(atPath: copy.path) {
                outputURL = copy
                music = restoredMusic
                outputName = TrailerNaming.outputFilename(
                    mode: record.outputMode == "mediaMusic" ? .mediaMusic : .trailer, date: record.updatedAt, generalMovie: generalMovie)
                status = "저장된 완성 영상을 불러왔습니다."
            }
        }
        var draft = TrailerSettingsDraft(sources: sources, total: record.total, clipLength: record.clipLength,
                                         aspectRatio: ratio, music: restoredMusic)
        draft.scenes = record.scenes
        if record.anchorsMigrated != true, var restoredScenes = draft.scenes {
            TrailerSceneEditor.migrateLegacyActionWindows(scenes: &restoredScenes, sources: sources)
            draft.scenes = restoredScenes
        }
        draft.nextSceneID = record.nextSceneID
        draft.knownIDs = Set(record.knownSourceIDs).union(sources.map(\.id))
        draft.batchCaption = record.batchCaption
        draft.introCard = record.introCard ?? TrailerTitleCard()
        draft.outroCard = record.outroCard ?? TrailerTitleCard()
        draft.budgetTarget = record.budgetTarget
        draft.clipChoiceExplicit = record.clipChoiceExplicit == true
        draft.projectSceneSeconds = record.projectSceneSeconds
        draft.textMark = record.textMark
        draft.voiceovers = record.voiceovers ?? []
        voiceFiles = [:]
        for take in draft.voiceovers where !take.relativeFile.isEmpty {
            let copy = bring(take.relativeFile)
            if files.fileExists(atPath: copy.path) { voiceFiles[take.stableID] = copy }
        }
        return draft
    }

    /// 저장된 편집본에서 되살린 영상은 편집본과 함께 저장된 것이므로(지난 영상은 저장하지 않는다)
    /// 되살린 편집 상태의 결과로 표시한다.
    func markRestoredOutput(_ revision: TrailerOutputRevision) {
        guard outputURL != nil, outputRevision == nil else { return }
        outputRevision = revision
    }

    /// 자동 계획을 같은 영상이 되는 장면 목록으로 옮겼을 때만 쓴다. 그 직전에 지금 결과였던 영상만
    /// 계속 지금 결과이고, 지난 편집으로 만든 영상은 그대로 지난 결과다.
    func carryOutputRevision(from previous: TrailerOutputRevision, to next: TrailerOutputRevision) {
        guard outputURL != nil, outputRevision == previous, renderingRevision == nil else { return }
        outputRevision = next
    }

    /// 지금 편집 상태(`revision`)로 만든 영상만 폰하드에 저장한다. 이름은 `outputName`
    /// (yyMMdd-HHmmss-예고편/뮤비.mp4)이고, 폰하드가 실제로 기록을 돌려준 뒤에만 저장됨이다.
    func save(to store: SharedInboxStore, revision: TrailerOutputRevision, isPrivate: Bool = false) {
        guard let outputURL, !isBusy, !isSaved, outputRevision == revision else { return }
        isBusy = true
        isSaving = true
        error = nil
        let savedName = outputName ?? TrailerNaming.outputFilename(mode: revision.mode, generalMovie: generalMovie)
        task = Task {
            defer { isSaving = false }
            do {
                let record = try await store.importDownloadedFile(at: outputURL,
                    originalFilename: savedName, contentTypeIdentifier: "public.mpeg-4",
                    isPrivate: isPrivate)
                if record.byteCount <= 0 {
                    self.error = "폰하드에 저장한 파일이 비어 있습니다. 다시 저장해 주세요."
                } else if self.outputURL == outputURL {
                    isSaved = true
                    savedRecordID = record.id
                    savedFilename = record.originalFilename
                    status = "폰하드에 저장했습니다 · \(record.originalFilename)"
                }
            } catch {
                self.error = "폰하드에 저장하지 못했습니다: \(error.localizedDescription)"
            }
            if Task.isCancelled { cleanup(reason: "cancelled during save") }
            isBusy = false
            task = nil
        }
    }

    /// 구버전으로 저장되어 타격 검증 정보가 없는 영상을 백그라운드에서 다시 분석한다. 결과는 `accept`가 true일 때만
    /// (같은 프로젝트·같은 편집 상태·아직 열려 있음) 소스 분석에 넣고, 장면은 건드리지 않는다. 닫히거나 정리되면 취소된다.
    func refreshLegacyAnalysis(accept: @escaping @MainActor () -> Bool, applied: @escaping @MainActor () -> Void) {
        let pending = sources.filter { unverifiedAnalysisIDs.contains($0.id) && !$0.isImage && $0.duration > 0 }
        guard !pending.isEmpty else { return }
        analysisRefreshTask?.cancel()
        isRefreshingLegacyAnalysis = true
        analysisRefreshTask = Task { @MainActor [weak self] in
            defer { self?.isRefreshingLegacyAnalysis = false }
            var fresh: [(id: Int, url: URL, analysis: AudioAnalysisResult)] = []
            for source in pending {
                guard !Task.isCancelled else { return }
                let buckets = max(192, min(2048, Int(min(1024, source.duration) * 2)))
                if let analysis = try? await AudioAnalysisService.analyze(url: source.url, bucketCount: buckets) {
                    fresh.append((source.id, source.url, analysis))
                }
            }
            guard let self, !Task.isCancelled, !fresh.isEmpty, accept() else { return }
            var changed = false
            for item in fresh {
                guard let index = self.sources.firstIndex(where: { $0.id == item.id && $0.url == item.url }) else { continue }
                let old = self.sources[index]
                self.sources[index] = VideoTrailerSource(id: old.id, name: old.name, url: old.url,
                    plan: VideoTrailerPlan(analysis: item.analysis, duration: old.duration),
                    isImage: false, contentTypeIdentifier: old.contentTypeIdentifier,
                    captureDate: old.captureDate, imageDurationRatio: old.imageDurationRatio,
                    imageDurationPolicyVersion: old.imageDurationPolicyVersion, isImportant: old.isImportant,
                    livePhotoID: old.livePhotoID, livePhotoChoice: old.livePhotoChoice, photoGroup: old.photoGroup)
                self.highlightAnalyzedIDs.insert(old.id)
                self.unverifiedAnalysisIDs.remove(old.id)
                changed = true
            }
            if changed { applied() }
        }
    }

    /// Called only by the user closing or cancelling this trailer. An export is cancelled
    /// only while it is still running; a finished session is left alone so its output is
    /// never discarded underneath the verification step.
    func stop() {
        isSuspending = false
        if let awakeActivityID { ScreenAwakeController.shared.finishActivity(awakeActivityID) }
        let session = exporter
        Self.logger.notice("trailer model \(self.identity, privacy: .public) stop: task \(self.task != nil ? 1 : 0, privacy: .public) export status \(session?.status.rawValue ?? -1, privacy: .public) output \(self.outputURL != nil ? 1 : 0, privacy: .public)")
        analysisRefreshTask?.cancel()
        task?.cancel()
        if let session, session.status == .exporting || session.status == .waiting { session.cancelExport() }
        if task == nil { cleanup(reason: "stop") }
    }

    /// Something of this session is worth coming back to.
    var hasResumableWork: Bool { !sources.isEmpty || outputURL != nil }

    /// Called when the user leaves the editor without discarding it. A staging, render or
    /// export still running is cancelled and only its own unfinished files are removed; a
    /// save to PhoneHard is left to finish. Nothing else of the session changes.
    func suspend() {
        guard task != nil, !isSaving else { return }
        Self.logger.notice("trailer model \(self.identity, privacy: .public) suspend: export status \(self.exporter?.status.rawValue ?? -1, privacy: .public) output \(self.outputURL != nil ? 1 : 0, privacy: .public)")
        isSuspending = true
        task?.cancel()
        if let session = exporter, session.status == .exporting || session.status == .waiting { session.cancelExport() }
    }

    /// Copies the picked music into this session's own folder while the editor is away,
    /// as a render does, so the pick does not depend on the PhoneHard file staying put.
    func pinMusic(_ music: TrailerMusicSelection?) {
        guard let music, let directory, musicSnapshots[music.recordID] == nil else { return }
        let original = music.url
        let copy = directory.appendingPathComponent("music-\(UUID().uuidString)")
            .appendingPathExtension(original.pathExtension)
        Task {
            let copied = await Task.detached(priority: .utility) {
                (try? FileManager.default.copyItem(at: original, to: copy)) != nil
            }.value
            guard copied else { return }
            if self.directory == directory, musicSnapshots[music.recordID] == nil {
                musicSnapshots[music.recordID] = copy
            } else {
                try? FileManager.default.removeItem(at: copy)
            }
        }
    }

    /// The picked music can still be read, from this session's copy or from PhoneHard.
    func holdsMusic(_ music: TrailerMusicSelection) -> Bool {
        let files = FileManager.default
        if let snapshot = musicSnapshots[music.recordID], files.fileExists(atPath: snapshot.path) { return true }
        return files.fileExists(atPath: music.url.path)
    }

    /// Checks a reopened session against what is really on disk. A finished video that is
    /// gone is no longer offered; staged copies that are gone are only reported, so the
    /// user decides whether to fetch them again.
    func reconcile() -> (sources: Bool, output: Bool) {
        let files = FileManager.default
        var outputLost = false
        if let outputURL, !files.fileExists(atPath: outputURL.path) {
            self.outputURL = nil
            outputRevision = nil
            outputName = nil
            savedFilename = nil
            scenes = []
            baseScenes = []
            music = nil
            isSaved = false
            outputLost = true
        }
        let sourcesLost = sources.contains { !files.fileExists(atPath: $0.url.path) }
        if sourcesLost || outputLost {
            Self.logger.notice("trailer model \(self.identity, privacy: .public) reopened stale: \(Self.workspaceState(directory: self.directory, output: self.outputURL, sources: self.sources), privacy: .public)")
        }
        return (sourcesLost, outputLost)
    }

    /// Stages every source again from the untouched originals after this session's own
    /// copies were lost. A finished video that is still there, and which sources the user
    /// took out, are kept.
    func restage(items: [RemoteFileItem], service: any RemoteFileService, mode: VideoTrailerMode) {
        guard !isBusy else { return }
        for source in sources { try? FileManager.default.removeItem(at: source.url) }
        sources = []
        activityBySourceID = [:]
        highlightAnalyzedIDs = []
        unverifiedAnalysisIDs = []
        analysisRefreshTask?.cancel()
        photoDurationsAnalyzed = false
        skippedSourceIDs = []
        skippedCount = 0
        recoveredCount = 0
        isStaged = false
        if let directory, !FileManager.default.fileExists(atPath: directory.path) {
            self.directory = nil
            musicSnapshots = [:]
        }
        start(items: items, service: service, mode: mode)
    }

    private func cleanup(reason: String) {
        let hadWorkspace = directory.map { FileManager.default.fileExists(atPath: $0.path) ? 1 : 0 } ?? -1
        Self.logger.notice("trailer model \(self.identity, privacy: .public) cleanup (\(reason, privacy: .public)): workspace \(hadWorkspace, privacy: .public) staged \(self.sources.count, privacy: .public) output \(self.outputURL != nil ? 1 : 0, privacy: .public)")
        analysisRefreshTask?.cancel()
        unverifiedAnalysisIDs = []
        exporter = nil
        sources = []
        scenes = []
        baseScenes = []
        music = nil
        isAwaitingSettings = false
        isStaged = false
        activityBySourceID = [:]
        musicSnapshots = [:]
        outputURL = nil
        outputRevision = nil
        renderingRevision = nil
        renderPlan = []
        outputName = nil
        savedFilename = nil
        exportProgress = nil
        joinProgress = nil
        removedSourceIDs = []
        skippedSourceIDs = []
        skippedCount = 0
        recoveredCount = 0
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }
}

/// Reports the bottom edge of the hosting window's usable area, so the editor can size itself to
/// what is really visible instead of the height it was proposed.
private struct TrailerWindowBottomReader: UIViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        view.setNeedsLayout()
    }

    final class ReaderView: UIView {
        var onChange: (CGFloat) -> Void = { _ in }
        private var last: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let window else { return }
            let bottom = window.bounds.height - window.safeAreaInsets.bottom
            guard abs(bottom - last) > 0.5 else { return }
            last = bottom
            DispatchQueue.main.async { [onChange] in onChange(bottom) }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }
    }
}

/// Present only while the trailer preview is fullscreen. It takes Escape ahead of the system's
/// modal-dismiss behaviour so the key leaves fullscreen instead of closing the editor. It
/// answers only when it lives in the topmost presented controller, so a share sheet, alert
/// or picker above it still gets its own Escape.
private struct TrailerFullscreenEscapeCatcher: UIViewControllerRepresentable {
    let onEscape: () -> Void

    func makeUIViewController(context: Context) -> EscapeController {
        let controller = EscapeController()
        controller.onEscape = onEscape
        return controller
    }

    func updateUIViewController(_ controller: EscapeController, context: Context) {
        controller.onEscape = onEscape
        controller.claimFirstResponder()
    }

    final class EscapeController: UIViewController {
        var onEscape: () -> Void = {}

        override var canBecomeFirstResponder: Bool { true }

        override var keyCommands: [UIKeyCommand]? {
            guard ownsTopmostPresentation else { return [] }
            let command = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapePressed))
            command.wantsPriorityOverSystemBehavior = true
            return [command]
        }

        private var ownsTopmostPresentation: Bool {
            guard var top = view.window?.rootViewController else { return false }
            while let presented = top.presentedViewController { top = presented }
            var current: UIViewController? = self
            while let controller = current {
                if controller === top { return true }
                current = controller.parent
            }
            return false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            claimFirstResponder()
        }

        func claimFirstResponder() {
            guard view.window != nil, !isFirstResponder else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.view.window != nil, self.ownsTopmostPresentation else { return }
                self.becomeFirstResponder()
            }
        }

        @objc private func escapePressed() { onEscape() }
    }
}

/// 하나의 표준 슬라이더에서 드래그 속도만 연속적으로 반영한다. 별도 미세조절 모드는 없다.
private struct TrailerTotalDurationSlider: UIViewRepresentable {
    @Binding var value: Double
    @Environment(\.isEnabled) private var isEnabled
    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }
    func makeUIView(context: Context) -> TrailerVelocityDurationSlider {
        let slider = TrailerVelocityDurationSlider()
        // 속도 추적과 tintColor를 쓰므로 Mac idiom에서도 iPad 슬라이더 동작을 유지한다.
        slider.preferredBehavioralStyle = .pad
        slider.minimumValue = 1
        slider.maximumValue = Float(VideoTrailerBatchPlan.maximumRequestedDuration)
        slider.isContinuous = true
        slider.accessibilityLabel = "예고편 총길이"
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return slider
    }
    func updateUIView(_ slider: TrailerVelocityDurationSlider, context: Context) {
        context.coordinator.value = $value
        slider.isEnabled = isEnabled
        slider.tintColor = UIColor(SkyBreezeTheme.accent)
        if !slider.isUserAdjusting { slider.setValue(Float(value.rounded()), animated: false) }
        slider.accessibilityValue = trailerDurationTitle(value)
    }
    @MainActor final class Coordinator: NSObject {
        var value: Binding<Double>
        init(value: Binding<Double>) { self.value = value }
        @objc func changed(_ slider: TrailerVelocityDurationSlider) {
            let seconds = Double(slider.value.rounded())
            slider.accessibilityValue = trailerDurationTitle(seconds)
            value.wrappedValue = seconds
        }
    }
}

private final class TrailerVelocityDurationSlider: UISlider {
    private(set) var isUserAdjusting = false
    private var accumulatedValue = 1.0
    private var lastX: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0
    private var smoothedSpeed: Double?

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(decreaseOneSecond)),
         UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(decreaseOneSecond)),
         UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(increaseOneSecond)),
         UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(increaseOneSecond))]
    }
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isEnabled else { return false }
        let point = touch.location(in: self)
        let track = trackRect(forBounds: bounds)
        let thumb = thumbRect(forBounds: bounds, trackRect: track, value: value)
        let initial = Double(value)
        let hitThumb = thumb.insetBy(dx: -8, dy: -8).contains(point)
        _ = super.beginTracking(touch, with: event)
        isUserAdjusting = true
        becomeFirstResponder()
        if hitThumb {
            accumulatedValue = initial
        } else {
            let limits = travelLimits()
            let fraction = min(1, max(0, Double((point.x - limits.lower) / limits.width)))
            let ordered = effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 - fraction : fraction
            accumulatedValue = Double(minimumValue) + ordered * Double(maximumValue - minimumValue)
        }
        lastX = point.x
        lastTimestamp = touch.timestamp
        smoothedSpeed = nil
        isHighlighted = true
        publishAccumulatedValue(force: !hitThumb)
        return true
    }
    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard isUserAdjusting else { return false }
        let x = touch.location(in: self).x
        let delta = Double(x - lastX)
        let elapsed = max(1.0 / 240, touch.timestamp - lastTimestamp)
        let speed = abs(delta) / elapsed
        let filtered = smoothedSpeed.map { $0 * 0.7 + speed * 0.3 } ?? speed
        smoothedSpeed = filtered
        let normalized = min(1, max(0, (filtered - 80) / 520))
        let smoothstep = normalized * normalized * (3 - 2 * normalized)
        let gain = 0.05 + 0.95 * smoothstep
        let direction = effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1.0 : 1.0
        accumulatedValue += direction * delta / Double(travelLimits().width)
            * Double(maximumValue - minimumValue) * gain
        accumulatedValue = min(Double(maximumValue), max(Double(minimumValue), accumulatedValue))
        lastX = x
        lastTimestamp = touch.timestamp
        publishAccumulatedValue()
        return true
    }
    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        let finalValue = value
        super.endTracking(touch, with: event)
        setValue(finalValue, animated: false)
        sendActions(for: .valueChanged)
        finishTracking()
    }
    override func cancelTracking(with event: UIEvent?) {
        let finalValue = value
        super.cancelTracking(with: event)
        setValue(finalValue, animated: false)
        sendActions(for: .valueChanged)
        finishTracking()
    }
    override func accessibilityIncrement() { adjustByOneSecond(1) }
    override func accessibilityDecrement() { adjustByOneSecond(-1) }
    @objc private func increaseOneSecond() { adjustByOneSecond(1) }
    @objc private func decreaseOneSecond() { adjustByOneSecond(-1) }
    private func adjustByOneSecond(_ delta: Float) {
        guard isEnabled else { return }
        setValue(min(maximumValue, max(minimumValue, value.rounded() + delta)), animated: false)
        accumulatedValue = Double(value)
        accessibilityValue = trailerDurationTitle(Double(value))
        sendActions(for: .valueChanged)
    }
    private func publishAccumulatedValue(force: Bool = false) {
        let seconds = Float(accumulatedValue.rounded())
        if force || abs(value - seconds) >= 0.5 {
            setValue(seconds, animated: false)
            sendActions(for: .valueChanged)
        } else { setValue(seconds, animated: false) }
    }
    private func finishTracking() {
        isUserAdjusting = false
        isHighlighted = false
        smoothedSpeed = nil
    }
    private func travelLimits() -> (lower: CGFloat, width: CGFloat) {
        let track = trackRect(forBounds: bounds)
        let minimum = thumbRect(forBounds: bounds, trackRect: track, value: minimumValue).midX
        let maximum = thumbRect(forBounds: bounds, trackRect: track, value: maximumValue).midX
        return (min(minimum, maximum), max(1, abs(maximum - minimum)))
    }
}

/// 와이드 시작/마지막 화면의 배경 후보 (사진 또는 비디오 스틸).
struct TrailerBackgroundCandidate: Identifiable, Sendable {
    var id: String {
        if let timestamp {
            return "\(source.id)@\(String(format: "%.3f", timestamp))"
        } else {
            return "\(source.id)"
        }
    }
    let source: VideoTrailerSource
    let timestamp: Double?
    var score: Double? = nil
}

/// 와이드 시작/마지막 화면의 배경 사진/스틸 후보 썸네일. 작은 크기로만 읽어 온다.
private struct TrailerCardPhotoThumbnail: View {
    let source: VideoTrailerSource
    var timestamp: Double? = nil
    var maxPixelSize: CGFloat = 320
    @State private var image: UIImage?

    var body: some View {
        Color(uiColor: .secondarySystemFill)
            .overlay {
                GeometryReader { geometry in
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                            .allowsHitTesting(false)
                    }
                }
            }
            .clipped()
        .task(id: "\(source.id)@\(timestamp ?? 0)@\(maxPixelSize)") {
            if source.isImage {
                let loaded = await trailerThumbnailImage(at: source.url, maxPixelSize: maxPixelSize)
                if !Task.isCancelled { image = loaded }
            } else {
                let loaded = try? await VideoTrailerModel.extractStillImage(source: source, at: timestamp ?? 0, maxPixelSize: maxPixelSize)
                if !Task.isCancelled { image = loaded }
            }
        }
    }
}

/// 로컬 품질 지표 및 지문 엔진을 재사용하여 활성 프로젝트 장면들에서 최대 30개의 최적·다양 배경 후보를 선별·순위화한다.
enum TrailerBackgroundRanker {
    static func rank(candidates: [TrailerBackgroundCandidate]) async -> [TrailerBackgroundCandidate] {
        guard !candidates.isEmpty else { return [] }
        if Task.isCancelled { return [] }

        // 1. 고유 후보 중복 제거
        var seenIDs = Set<String>()
        var distinctCandidates: [TrailerBackgroundCandidate] = []
        for c in candidates {
            if !seenIDs.contains(c.id) {
                seenIDs.insert(c.id)
                distinctCandidates.append(c)
            }
        }
        guard !distinctCandidates.isEmpty else { return [] }

        struct ScoredCandidate: Sendable {
            let candidate: TrailerBackgroundCandidate
            let measurement: VideoTrailerPhotoQuality.Measurement
            let score: Double
            let originalIndex: Int
        }

        // 2. UI 스레드 밖에서 저해상도(~240px)로 순차 디코드 및 객관 지표 측정
        var scoredList: [ScoredCandidate] = []
        for (index, candidate) in distinctCandidates.enumerated() {
            if Task.isCancelled { return [] }
            let measurement: VideoTrailerPhotoQuality.Measurement?
            if candidate.source.isImage {
                measurement = await VideoTrailerPhotoQuality.measure(
                    fileAt: candidate.source.url,
                    maxPixelSize: 240,
                    includeAesthetics: false
                )
            } else {
                guard let uiImage = try? await VideoTrailerModel.extractStillImage(
                    source: candidate.source,
                    at: candidate.timestamp ?? 0,
                    maxPixelSize: 240
                ), let cgImage = uiImage.cgImage else {
                    continue
                }
                if Task.isCancelled { return [] }

                let pixelCount = cgImage.width * cgImage.height
                measurement = await VideoTrailerPhotoQuality.measure(
                    cgImage: cgImage,
                    originalPixelCount: max(1, pixelCount),
                    includeAesthetics: false
                )
            }
            if Task.isCancelled { return [] }
            guard let measurement else {
                continue
            }

            // 3. 점수 계산: 0.65 선명도 + 0.35 노출 정규화 점수 기본
            var score = 0.65 * measurement.sharpnessScore + 0.35 * measurement.exposureScore

            // 극단적 흑백(너무 어둡거나 날아간 사진) 감점
            let meanLum = VideoTrailerPhotoQuality.meanLuminance(of: measurement)
            if measurement.exposureScore < 0.15 || meanLum < 18 || meanLum > 238 {
                score *= 0.2
            }

            // 심한 흐림 감점
            if measurement.sharpnessScore < 0.08 {
                score *= 0.25
            }

            scoredList.append(ScoredCandidate(
                candidate: candidate,
                measurement: measurement,
                score: score,
                originalIndex: index
            ))
        }

        if Task.isCancelled { return [] }

        // 4. 안정적 정렬 (점수 내림차순, 기존 순서 오름차순, id 오름차순)
        scoredList.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.00001 {
                return lhs.score > rhs.score
            }
            if lhs.originalIndex != rhs.originalIndex {
                return lhs.originalIndex < rhs.originalIndex
            }
            return lhs.candidate.id < rhs.candidate.id
        }

        // 5. 지문 근접도를 사용한 유사 복제 필터링 후 상위 최대 30개 유지
        var retained: [TrailerBackgroundCandidate] = []
        var retainedMeasurements: [VideoTrailerPhotoQuality.Measurement] = []

        for item in scoredList {
            if retained.count >= 30 { break }

            let isNearDuplicate = retainedMeasurements.contains { existing in
                if let closeness = VideoTrailerPhotoQuality.closeness(item.measurement, existing), closeness > 0.50 {
                    return true
                }
                return false
            }

            if !isNearDuplicate {
                var candidateWithScore = item.candidate
                candidateWithScore.score = item.score
                retained.append(candidateWithScore)
                retainedMeasurements.append(item.measurement)
            }
        }

        return retained
    }
}

/// 편집기 미리보기 위에 항상 보이는 재생/일시 정지 버튼. 타임라인 클릭과 같은 브리지로 지금 위치에서 재생한다.
struct TrailerPreviewPlayPauseButton: View {
    @ObservedObject var bridge: TrailerTimelineBridge

    var body: some View {
        Button { bridge.togglePlayback() } label: {
            SharedPlayerCircleLabel(systemImage: bridge.isPlaying ? "pause.fill" : "play.fill")
        }
        .buttonStyle(.plain)
        .disabled(!bridge.hasPlayer)
        .opacity(bridge.hasPlayer ? 1 : 0.5)
        .accessibilityLabel(bridge.isPlaying ? "일시 정지" : "재생")
        #if targetEnvironment(macCatalyst)
        .keyboardShortcut(.space, modifiers: [])
        #endif
    }
}
