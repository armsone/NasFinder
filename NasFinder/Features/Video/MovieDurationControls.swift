import SwiftUI

enum MovieDurationEditor {
    static func length(_ scene: TrailerEditScene) -> Double { scene.length / TrailerSceneEditor.outputRate(scene) }

    /// Work in source time for boundaries and in presentation time for what the user sees.
    static func resize(_ scene: inout TrailerEditScene, source: VideoTrailerSource, output: Double, mayShiftStart: Bool = false) {
        guard output.isFinite else { return }
        let available = source.isImage ? VideoTrailerBatchPlan.maximumRequestedDuration : max(0, source.duration - max(0, scene.start))
        let rate = TrailerSceneEditor.outputRate(scene)
        let ceiling = source.isImage ? VideoTrailerBatchPlan.maximumRequestedDuration * rate : (mayShiftStart && source.duration > 0 ? source.duration : available)
        let length = min(ceiling, max(min(ceiling, 1.0 / 30), output * rate))
        if !source.isImage {
            let start = min(max(0, scene.start), max(0, source.duration - length))
            scene.start = start
            if let a = scene.actionStart, let b = scene.actionEnd {
                let lo = max(a, start), hi = min(b, start + length)
                scene.actionStart = hi > lo ? lo : nil
                scene.actionEnd = hi > lo ? hi : nil
            }
        }
        scene.length = length
    }

    static func fit(_ scenes: inout [TrailerEditScene], sources: [VideoTrailerSource], target: Double,
                    intro: Double, outro: Double, voiceEnd: Double) -> Double {
        let current = intro + outro + TrailerSceneEditor.outputBodyDuration(scenes, outroLength: outro)
        let plan = proposal(scenes: scenes, sources: sources, current: current, target: target,
                            strategy: .all, intro: intro, outro: outro, voiceEnd: voiceEnd, music: nil)
        scenes = plan.edits
        return plan.actual
    }

}

enum MovieTimeStrategy: String, CaseIterable {
    case all = "모든 장면 유지"
    case highlights = "하이라이트"
}

struct MovieTimeProposal {
    var edits: [TrailerEditScene]
    var actual: Double
    var kept: Int
    var protected: Int
    var available: Int
    var averageClipLength: Double {
        guard kept > 0 else { return 0 }
        return edits.reduce(0.0) { $0 + ($1.excluded ? 0 : MovieDurationEditor.length($1)) } / Double(kept)
    }
    var introSeconds: Double?
    var outroSeconds: Double?
    var durationLimit: Double?
    var changed = false
    var limitation: String?
    var blocked: String?
}

extension MovieDurationEditor {
    static func proposal(scenes: [TrailerEditScene], sources: [VideoTrailerSource], current: Double, target: Double,
                         strategy: MovieTimeStrategy, intro: Double, outro: Double, voiceEnd: Double,
                         music: TrailerMusicSelection?, voiceRanges: [Range<Double>] = []) -> MovieTimeProposal {
        var result = MovieTimeProposal(edits: scenes, actual: current, kept: scenes.filter { !$0.excluded }.count,
                                       protected: 0, available: scenes.filter { !$0.excluded }.count)
        guard target.isFinite, target > 0, target <= VideoTrailerBatchPlan.maximumRequestedDuration else { return result }
        let requestedFrames = max(1, Int((target * 30).rounded()))
        let requested = Double(requestedFrames) / 30
        guard abs(requested - current) >= 0.5 / 30 else { return result }
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var pool = scenes.indices.filter { !scenes[$0].excluded }
        if requested > current {
            pool = scenes.indices.filter { i in
                let scene = scenes[i]
                return !scene.excluded || (scene.movieHighlightOmitted == true && scene.budgetExcluded &&
                    !scene.manual.contains(.exclusion) && scene.groupExcluded != true)
            }
        }
        guard !pool.isEmpty else { result.blocked = "먼저 장면을 하나 이상 포함하세요."; return result }
        guard pool.allSatisfy({ i in
            guard let source = byID[scenes[i].sourceID] else { return false }
            return source.isImage || source.duration > 0
        }) else { result.blocked = "길이를 확인할 수 없는 원본을 다시 연결하세요."; return result }
        result.available = pool.count
        var introFrames = max(0, Int((intro * 30).rounded()))
        var outroFrames = max(0, Int((outro * 30).rounded()))
        let cardBudget = requestedFrames - min(pool.count, requestedFrames)
        if introFrames + outroFrames > cardBudget {
            let retained = max(0, cardBudget)
            introFrames = Int((Double(retained * introFrames) / Double(max(1, introFrames + outroFrames))).rounded())
            outroFrames = retained - introFrames
        }
        if introFrames < 30 { introFrames = 0 }
        if outroFrames < 30 { outroFrames = 0 }
        let introTime = Double(introFrames) / 30, outroTime = Double(outroFrames) / 30
        let budget = requestedFrames - introFrames - outroFrames
        let count = min(pool.count, budget)
        let kept = Set((0..<count).map { slot in pool[min(pool.count-1, (2 * slot + 1) * pool.count / (2 * count))] })
        for i in pool {
            result.edits[i].excluded = !kept.contains(i)
            result.edits[i].budgetExcluded = !kept.contains(i)
            result.edits[i].movieHighlightOmitted = kept.contains(i) ? nil : true
        }
        let indices = pool.filter { kept.contains($0) }
        let baseline = result.edits
        let weights = indices.map { max(1.0 / 30, length(scenes[$0])) }
        let baseSum = weights.reduce(0, +)
        // Integer-frame allocation uses cumulative rounding, so hundreds of cuts cannot accumulate drift.
        func allocate(_ frames: Int) -> [TrailerEditScene] {
            var edits = baseline, cumulative = 0.0, previous = 0
            for (position,i) in indices.enumerated() {
                let source = byID[scenes[i].sourceID]!
                cumulative += weights[position]
                let end = position == indices.count - 1 ? frames : min(frames - (indices.count - position - 1),
                    max(previous + 1, Int((Double(frames) * cumulative / baseSum).rounded())))
                let seconds = Double(end - previous) / 30
                previous = end
                var scene = edits[i]
                var tuning = scene.adjustments
                let normalRate = tuning?.movieTimeRate == true ? 1.0 : TrailerSceneEditor.outputRate(scene)
                let wanted = seconds * normalRate
                let sourceLength = source.isImage ? wanted : min(source.duration, wanted)
                if !source.isImage {
                    let oldMid = scene.start + scene.length / 2
                    let inside = (source.plan.analysis.verifiedPeakTimes + source.plan.analysis.transientTimes).filter {
                        $0 >= scene.start && $0 <= scene.start + scene.length
                    }
                    let preferred = inside.min { abs($0 - oldMid) < abs($1 - oldMid) } ?? oldMid
                    scene.start = max(0, min(source.duration - sourceLength, preferred - sourceLength / 2))
                } else { scene.start = 0 }
                scene.length = sourceLength
                if let a = scene.actionStart, let b = scene.actionEnd {
                    let lo = max(a, scene.start), hi = min(b, scene.start + sourceLength)
                    scene.actionStart = hi > lo ? lo : nil
                    scene.actionEnd = hi > lo ? hi : nil
                }
                if !source.isImage && wanted > source.duration + 0.000001 {
                    if tuning == nil { tuning = TrailerClipAdjustments() }
                    tuning?.rate = sourceLength / seconds
                    tuning?.movieTimeRate = true
                } else if tuning?.movieTimeRate == true {
                    tuning?.rate = normalRate
                    tuning?.movieTimeRate = nil
                }
                scene.adjustments = tuning
                scene.chosenMovieTime = true
                edits[i] = scene
            }
            return edits
        }
        func total(_ edits: [TrailerEditScene]) -> Double {
            introTime + outroTime + TrailerSceneEditor.outputBodyDuration(edits, outroLength: outroTime)
        }
        var budgeted = budget
        var fitted = allocate(budgeted)
        // Dissolves overlap output time. Keep each user's transition while adding only
        // as many presentation frames as the resulting timeline actually overlaps.
        for _ in 0..<20 {
            let difference = Int(((requested - total(fitted)) * 30).rounded())
            if difference == 0 { break }
            budgeted = max(indices.count, budgeted + difference)
            fitted = allocate(budgeted)
        }
        result.edits = fitted
        result.kept = indices.count
        result.introSeconds = introTime
        result.outroSeconds = outroTime
        result.durationLimit = requested
        result.actual = total(fitted)
        result.changed = fitted != scenes || abs(result.actual - current) >= 0.5 / 30
        return result
    }

    static func displayTime(_ value: Double) -> String {
        let hundredths = Int((max(0, value.isFinite ? value : 0) * 100).rounded())
        let minutes = hundredths / 6_000, seconds = Double(hundredths % 6_000) / 100
        if minutes == 0 { return MovieDurationControls.seconds(seconds) }
        return seconds == 0 ? "\(minutes)분" : "\(minutes)분 " + MovieDurationControls.seconds(seconds)
    }

    static func clockTime(_ seconds: Double) -> String {
        let time = max(0, seconds.isFinite ? seconds : 0)
        let formatted = entryTime(time)
        if formatted.contains(":") { return formatted }
        let prefix = (time * 100).rounded() < 1_000 ? "0:0" : "0:"
        return prefix + formatted
    }

    static func entryTime(_ time: Double) -> String {
        let hundredths = Int((max(0, time) * 100).rounded())
        let seconds = Double(hundredths % 6000) / 100
        var last = seconds.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
        guard hundredths >= 6000 else { return last }
        if seconds < 10 { last = "0" + last }
        return "\(hundredths / 6000):" + last
    }
}

struct MovieSceneDefaultPlan {
    var edits: [TrailerEditScene]
    var actual: Double
    var covered: Int
    var held: Int
    var shortVideos: Int
    var changed: Bool
    var blocked: String?
}

extension MovieDurationEditor {
    static func applySceneDefault(_ seconds: Double, to scene: inout TrailerEditScene, source: VideoTrailerSource) -> Bool {
        guard seconds.isFinite, seconds > 0, !scene.excluded, scene.manual.isEmpty else { return false }
        resize(&scene, source: source, output: seconds)
        scene.chosenMovieTime = true
        return true
    }

    private static func narrationTiming(_ scenes: [TrailerEditScene], intro: Double, voiceRanges: [Range<Double>])
        -> (ids: Set<Int>, tail: (id: Int, seconds: Double)?) {
        guard !voiceRanges.isEmpty else { return ([], nil) }
        let inputs = scenes.filter { !$0.excluded && $0.length > 0 }.map {
            TrailerClipInput(sceneID: $0.id, sourceID: $0.sourceID, sourceStart: $0.start,
                             sourceLength: $0.length, rate: TrailerSceneEditor.outputRate($0),
                             requestedOutgoingOverlap: $0.adjustments?.transition?.dissolveDuration ?? 0)
        }
        guard let mapping = try? TrailerClipTimeMappingFactory.buildTimelineMappings(clips: inputs, allowMovieSlowMotion: true) else {
            return (Set(inputs.map(\.sceneID)), nil)
        }
        guard let lastNarrated = mapping.lastIndex(where: { clip in
            let start = intro + clip.outputStart
            return voiceRanges.contains { $0.overlaps(start..<(start + clip.outputDuration)) }
        }) else { return ([], nil) }
        // Previous cuts establish the absolute narration position. Keep the narrated portion
        // of the final cut at its original source start; unspoken material after it may shrink.
        let clip = mapping[lastNarrated]
        let ids = Set(mapping[...lastNarrated].map(\.sceneID))
        let start = intro + clip.outputStart
        let end = start + clip.outputDuration
        guard clip.incomingOverlap == 0, clip.outgoingOverlap == 0,
              let last = voiceRanges.filter({ $0.overlaps(start..<end) }).map(\.upperBound).max(),
              last < end else { return (ids, nil) }
        return (ids, (clip.sceneID, last - start))
    }

    static func sceneDefaultPlan(_ seconds: Double, previous: Double?, scenes: [TrailerEditScene],
                                 sources: [VideoTrailerSource], intro: Double, outro: Double,
                                 voiceovers: [TrailerVoiceoverTake], music: TrailerMusicSelection?) -> MovieSceneDefaultPlan {
        let voiceRanges = voiceovers.compactMap(\.hardOutputRange)
        let voiceEnd = voiceRanges.map(\.upperBound).max() ?? 0
        let narrated = narrationTiming(scenes, intro: intro, voiceRanges: voiceRanges).ids
        var edits = scenes, covered = 0, shortVideos = 0
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for i in edits.indices {
            if !narrated.contains(edits[i].id), let source = byID[edits[i].sourceID], applySceneDefault(seconds, to: &edits[i], source: source) {
                covered += 1
                if !source.isImage, length(edits[i]) + 1.0 / 30 < seconds { shortVideos += 1 }
            }
        }
        if zip(edits, scenes).allSatisfy({ $0.start == $1.start && $0.length == $1.length }) {
            // A future default alone does not change the already rendered cut.
            edits = scenes
        }
        let actual = max(voiceEnd, intro + outro + TrailerSceneEditor.outputBodyDuration(edits, outroLength: outro))
        var blocked: String?
        if actual > VideoTrailerBatchPlan.maximumRequestedDuration {
            blocked = "영화가 2시간을 넘습니다. 더 짧은 기본 길이를 선택하세요."
        } else if let music, music.policy == .loopMusic, music.duration > 0,
                  ceil((actual - intro - outro) / music.duration - 0.000001) > Double(TrailerMusic.maximumRepeats) {
            blocked = "현재 음악의 반복 한도를 넘습니다. 더 짧은 기본 길이를 선택하세요."
        }
        return MovieSceneDefaultPlan(edits: edits, actual: actual, covered: covered,
                                     held: scenes.filter { !$0.excluded }.count - covered, shortVideos: shortVideos,
                                     changed: previous != seconds || edits != scenes, blocked: blocked)
    }
}

struct MovieTimeButton: View {
    let title: String
    let value: String
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.body.weight(.semibold)).frame(width: 24)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 3)
                Text(value).font(.subheadline.bold().monospacedDigit())
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12).padding(.vertical, 3).frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MovieTimeButtonStyle())
        .accessibilityLabel(title + ", " + value)
    }
}

private struct MovieTimeButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(configuration.isPressed ? MoviePalette.paper : MoviePalette.teal)
            .background(configuration.isPressed ? MoviePalette.teal : MoviePalette.mist, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(MoviePalette.teal.opacity(isFocused ? 1 : 0.4), lineWidth: isFocused ? 2 : 1)
            }
    }
}

enum MovieTimingSection { case all, movie, scenes }

enum MovieProjectTimeTarget: String, Identifiable {
    case movie, sceneDefault
    var id: Self { self }
}

struct MovieDurationControls: View {
    var section: MovieTimingSection = .all
    var includedCount: Int = 0
    let whole: Double
    let sceneDefault: Double?
    let suggestedDefault: Double
    let musicLength: Double?
    let strategyPlan: (Double, MovieTimeStrategy) -> MovieTimeProposal
    let defaultPlan: (Double) -> MovieSceneDefaultPlan
    let makePreview: (MovieTimeProposal) -> TrailerDraftPreviewInput?
    let aspect: OutputAspectRatio?
    let pausePreview: () -> Void
    let setWhole: (MovieTimeProposal) -> Void
    let setDefault: (Double, MovieSceneDefaultPlan) -> Void
    var showInInspector: ((MovieProjectTimeTarget) -> Void)? = nil
    var openTarget: MovieProjectTimeTarget? = nil
    var close: (() -> Void)? = nil
    @State private var editing: MovieProjectTimeTarget?
    static func seconds(_ time: Double) -> String { time.formatted(.number.precision(.fractionLength(0...2))) + "초" }

    private func open(_ target: MovieProjectTimeTarget) {
        pausePreview()
        if let showInInspector { showInInspector(target) } else { editing = target }
    }

    @ViewBuilder var body: some View {
        if let openTarget, let close {
            entryScreen(openTarget, close: close)
        } else {
            buttons.sheet(item: $editing) { entryScreen($0) }
        }
    }

    private var defaultButton: some View {
        MovieTimeButton(title: "장면 기본 길이", value: sceneDefault.map(Self.seconds) ?? "자동", symbol: "square.stack.3d.up") {
            open(.sceneDefault)
        }.accessibilityIdentifier("movieSceneDefaultTime")
    }

    private var buttons: some View {
        VStack(spacing: 6) {
            if section != .scenes {
                MovieTimeButton(title: "영화 전체 길이", value: MovieDurationEditor.clockTime(whole), symbol: "clock") {
                    open(.movie)
                }.accessibilityLabel("영화 전체 길이, " + MovieDurationEditor.displayTime(whole))
                    .accessibilityIdentifier("movieTotalTime")
            }
            if section != .movie {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("장면 " + String(includedCount) + "개").font(.headline).fixedSize()
                        Spacer(minLength: 10)
                        defaultButton.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("장면 " + String(includedCount) + "개").font(.headline)
                        defaultButton
                    }
                }
            }
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder private func entryScreen(_ entry: MovieProjectTimeTarget, close: (() -> Void)? = nil) -> some View {
        switch entry {
        case .movie:
            MovieTimeEntry(title: "영화 전체 길이", initial: whole, presets: [5, 15, 30, 60, 180, 300], music: musicLength,
                           propose: strategyPlan, preview: makePreview, aspect: aspect, close: close) { _, plan in
                if let plan { setWhole(plan) }
            }
        case .sceneDefault:
            MovieTimeEntry(title: "장면 기본 길이", initial: sceneDefault ?? suggestedDefault, presets: [0.5, 1, 2, 4, 6], music: nil,
                           defaultPlan: defaultPlan, currentWhole: whole, close: close) { seconds, _ in setDefault(seconds, defaultPlan(seconds)) }
        }
    }
}

struct MovieSelectedSceneTime: View {
    let scene: TrailerEditScene
    let ordinal: Int
    let setDuration: (Int, Double) -> Void
    let pausePreview: () -> Void
    var showInInspector: (() -> Void)? = nil
    var close: (() -> Void)? = nil
    @State private var editing = false
    private var title: String { "이 장면만 · " + String(ordinal) + "번" }
    private var duration: Double { MovieDurationEditor.length(scene) }

    @ViewBuilder var body: some View {
        if let close {
            entry(close: close)
        } else {
            HStack(spacing: 5) {
                Label("이 장면만 · " + String(ordinal) + "번", systemImage: "rectangle").font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button { pausePreview(); setDuration(scene.id, max(1.0 / 30, duration - 0.1)) } label: {
                    Image(systemName: "minus").frame(width: 44, height: 44)
                }.accessibilityLabel("이 장면 0.1초 줄이기")
                Button {
                    pausePreview()
                    if let showInInspector { showInInspector() } else { editing = true }
                } label: {
                    Text(MovieDurationControls.seconds(duration)).font(.subheadline.bold().monospacedDigit())
                        .padding(.horizontal, 5).frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("이 장면만 · " + String(ordinal) + "번, " + MovieDurationControls.seconds(duration))
                    .accessibilityIdentifier("movieClipTime")
                Button { pausePreview(); setDuration(scene.id, duration + 0.1) } label: {
                    Image(systemName: "plus").frame(width: 44, height: 44)
                }.accessibilityLabel("이 장면 0.1초 늘리기")
            }.buttonStyle(MovieTimeButtonStyle()).padding(.horizontal, 8)
            .sheet(isPresented: $editing) { entry() }
        }
    }

    private func entry(close: (() -> Void)? = nil) -> some View {
        MovieTimeEntry(title: title, initial: duration, presets: [0.5, 1, 2, 4, 6], music: nil, close: close) { seconds, _ in
            setDuration(scene.id, seconds)
        }
    }
}

private struct MovieTimeEntry: View {
    let title: String
    let initial: Double
    let presets: [Double]
    let music: Double?
    let propose: ((Double, MovieTimeStrategy) -> MovieTimeProposal)?
    let preview: ((MovieTimeProposal) -> TrailerDraftPreviewInput?)?
    let aspect: OutputAspectRatio?
    let defaultPlan: ((Double) -> MovieSceneDefaultPlan)?
    let currentWhole: Double?
    let close: (() -> Void)?
    let apply: (Double, MovieTimeProposal?) -> Void
    @State private var input: String
    @State private var previewing = false
    @FocusState private var keyboard: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    init(title: String, initial: Double, presets: [Double], music: Double?,
         propose: ((Double, MovieTimeStrategy) -> MovieTimeProposal)? = nil,
         preview: ((MovieTimeProposal) -> TrailerDraftPreviewInput?)? = nil, aspect: OutputAspectRatio? = nil,
         defaultPlan: ((Double) -> MovieSceneDefaultPlan)? = nil, currentWhole: Double? = nil,
         close: (() -> Void)? = nil, apply: @escaping (Double, MovieTimeProposal?) -> Void) {
        self.close = close
        self.defaultPlan = defaultPlan; self.currentWhole = currentWhole
        self.title = title; self.initial = initial; self.presets = presets; self.music = music
        self.propose = propose; self.preview = preview; self.aspect = aspect; self.apply = apply
        _input = State(initialValue: MovieDurationEditor.entryTime(initial))
    }

    private func finish() {
        if let close { close() } else { dismiss() }
    }

    private var parsed: (value: Double?, message: String?) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !text.isEmpty else { return (nil, "목표 시간을 입력하세요.") }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return (nil, "분과 초는 1:30처럼 입력하세요.") }
        var total = 0.0
        for (i, part) in parts.enumerated() {
            guard part.allSatisfy({ $0.isNumber || $0 == "." }),
                  let n = Double(part), n.isFinite, n >= 0, i == parts.count - 1 || n.rounded() == n else {
                return (nil, "초를 숫자로 입력하거나 1:30처럼 분과 초를 나눠 주세요.")
            }
            guard i == 0 || n < 60 else { return (nil, "콜론 다음의 분·초는 60보다 작게 입력하세요.") }
            total = total * 60 + n
        }
        guard total > 0 else { return (nil, "0초보다 길게 입력하세요.") }
        guard total <= VideoTrailerBatchPlan.maximumRequestedDuration else { return (nil, "최대 2시간까지 입력할 수 있습니다.") }
        return (total, nil)
    }
    var body: some View {
        let (value, issue) = parsed
        let plan = value.flatMap { propose?($0, .all) }
        let suggested = value.flatMap { defaultPlan?($0) }
        let blocked = plan?.blocked ?? suggested?.blocked
        let hasChange = suggested?.changed ?? plan?.changed ?? (value.map { abs($0 - initial) > 0.0051 } ?? false)
        let form = ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(propose != nil ? "목표 시간" : (defaultPlan != nil ? "자동 장면 한 개당" : "이 장면의 길이")).font(.headline)
                    if let issue {
                        Text(issue)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    let colonCount = input.filter { $0 == ":" }.count
                    let unit = colonCount > 1 ? "시:분:초" : (colonCount == 1 ? "분:초" : "초")
                    HStack(spacing: 8) {
                        TextField("예: 1:30 또는 90", text: $input)
                            .font(.title2.monospacedDigit()).keyboardType(.numbersAndPunctuation).focused($keyboard)
                            .textFieldStyle(.plain).accessibilityIdentifier("movieTimeInput")
                            .accessibilityLabel("목표 시간, " + unit)
                        Text(unit).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false).accessibilityHidden(true)
                    }.padding(.horizontal, 12).padding(.vertical, 5).frame(minHeight: 48)
                        .background(MoviePalette.surface, in: RoundedRectangle(cornerRadius: 9))
                        .overlay { RoundedRectangle(cornerRadius: 9).stroke(MoviePalette.ink.opacity(0.27)) }

                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 98 : 72), spacing: 7)], spacing: 6) {
                    ForEach(presets, id: \.self) { time in
                        Button { input = MovieDurationEditor.entryTime(time); keyboard = false } label: {
                            Text(MovieDurationEditor.displayTime(time)).font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(value == time ? MoviePalette.teal : MoviePalette.surface, in: RoundedRectangle(cornerRadius: 9))
                                .foregroundStyle(value == time ? MoviePalette.paper : MoviePalette.ink)
                        }.buttonStyle(.plain)
                    }
                }
                if let music, music > 0 {
                    Button {
                        input = MovieDurationEditor.entryTime(music); keyboard = false
                    } label: { Label("음악 한 곡 · " + MovieDurationEditor.displayTime(music), systemImage: "music.note").frame(minHeight: 44) }
                }
                if let suggested, let currentWhole {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("영화 전체 길이").font(.headline)
                        Text(MovieDurationEditor.displayTime(currentWhole) + " → " + MovieDurationEditor.displayTime(suggested.actual))
                            .font(.body.bold().monospacedDigit()).accessibilityIdentifier("movieSceneDefaultResult")
                        Text("자동 장면 " + String(suggested.covered) + "개 · 기존 길이 유지 " + String(suggested.held) + "개")
                        if suggested.shortVideos > 0 { Text("짧은 영상 " + String(suggested.shortVideos) + "개는 사용 가능한 구간까지 담습니다.").font(.caption) }
                        Text("이후 추가하는 자동 장면에도 적용합니다.").font(.caption)
                        if let blocked = suggested.blocked { Text(blocked) }
                    }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        .background(MoviePalette.surface, in: RoundedRectangle(cornerRadius: 12))
                }
                if let plan {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("예상 결과").font(.headline)
                        Text("현재 " + MovieDurationEditor.displayTime(initial) + " → " + MovieDurationEditor.displayTime(plan.actual))
                            .font(.body.bold().monospacedDigit()).accessibilityIdentifier("movieTimeResult")
                        Text("포함 \(plan.kept)장면 / \(plan.available)장면")
                            .font(.subheadline).accessibilityIdentifier("movieTimeCount")
                        if plan.kept > 1 && (plan.averageClipLength < 0.8 || plan.kept < plan.available) {
                            Text("장면당 평균 " + MovieDurationEditor.displayTime(plan.averageClipLength))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let detail = plan.blocked ?? plan.limitation { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                        if plan.blocked == nil && plan.kept > 0 {
                            Button { keyboard = false; previewing = true } label: {
                                Label("예상 영상 미리보기", systemImage: "play.circle").frame(minHeight: 44)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        .background(MoviePalette.surface, in: RoundedRectangle(cornerRadius: 12))
                }
            }.padding(18).frame(maxWidth: 570)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(MoviePalette.paper.ignoresSafeArea())
        .foregroundStyle(MoviePalette.ink).tint(MoviePalette.teal)
        let cancel = Button("취소", action: finish)
        let accept = Button("적용") {
            if let value, hasChange, blocked == nil { apply(value, plan); finish() }
        }.disabled(!hasChange || value == nil || blocked != nil)

        if close != nil {
            VStack(spacing: 0) {
                HStack {
                    if previewing {
                        Button("시간 설정으로 돌아가기", systemImage: "chevron.backward") { previewing = false }
                            .keyboardShortcut(.cancelAction)
                    } else {
                        cancel.keyboardShortcut(.cancelAction)
                        Spacer()
                        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        accept
                    }
                }.padding(.horizontal, 8).frame(minHeight: 44)
                Divider()
                if previewing { previewContent(plan) } else { form }
            }.background(MoviePalette.paper).tint(MoviePalette.teal)
        } else {
            NavigationStack {
                form
                    .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { cancel }
                        ToolbarItem(placement: .confirmationAction) { accept }
                        ToolbarItemGroup(placement: .keyboard) {
                            Spacer()
                            Button("입력 완료") { keyboard = false }
                        }
                    }
                    .navigationDestination(isPresented: $previewing) { previewContent(plan) }
            }
        }
    }

    @ViewBuilder private func previewContent(_ plan: MovieTimeProposal?) -> some View {
        if let plan, let media = preview?(plan) {
            MovieTimePreview(input: media, aspect: aspect)
        } else {
            ContentUnavailableView("미리보기를 준비할 수 없습니다", systemImage: "film",
                                   description: Text("편집으로 돌아가 원본 미디어를 확인해 주세요."))
        }
    }
}

private struct MovieTimePreview: View {
    let input: TrailerDraftPreviewInput
    let aspect: OutputAspectRatio?
    @StateObject private var bridge = TrailerTimelineBridge()
    var body: some View {
        VStack(spacing: 10) {
            TrailerDraftPreviewPlayer(input: input, aspectRatio: aspect, bridge: bridge)
            HStack {
                Button { bridge.togglePlayback() } label: {
                    Label(bridge.isPlaying ? "일시 정지" : "재생", systemImage: bridge.isPlaying ? "pause.fill" : "play.fill")
                        .frame(minHeight: 44)
                }.disabled(!bridge.hasPlayer)
                    .accessibilityIdentifier("movieTimePreviewPlayback")
                    .accessibilityLabel(bridge.isPlaying ? "일시 정지" : "재생")
                Spacer()
                Text(MovieDurationEditor.displayTime(bridge.currentSeconds) + " / " + MovieDurationEditor.displayTime(input.totalDuration))
                    .font(.subheadline.monospacedDigit()).accessibilityIdentifier("movieTimePreviewClock")
            }.padding(.horizontal)
        }.navigationTitle("예상 영상").navigationBarTitleDisplayMode(.inline)
            .onDisappear { bridge.pauseHandler?() }
    }
}
