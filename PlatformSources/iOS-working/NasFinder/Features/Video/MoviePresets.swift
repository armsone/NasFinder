import Foundation

enum MoviePreset: String, CaseIterable, Identifiable {
    case daily = "일상 영화", quick = "퀵 무비", travel = "여행 영화", life = "인생 영화", golf = "골프 영화"
    var id: Self { self }
    var symbol: String {
        switch self { case .daily: "sun.max"; case .quick: "bolt.fill"; case .travel: "map"; case .life: "photo.on.rectangle"; case .golf: "figure.golf" }
    }

    func apply(to draft: inout TrailerSettingsDraft) {
        let seconds: Double = self == .golf ? 4 : (self == .life || self == .daily) ? 2 : 1
        draft.clipLength = seconds
        draft.projectSceneSeconds = seconds
        draft.total = VideoTrailerBatchPlan.recommendedTotal(sources: draft.sources, clipLength: seconds)
        let track: MovieSampleTrack? = switch self {
        case .quick: .daily
        case .travel: .travel
        case .golf: .golf
        case .daily, .life: nil
        }
        draft.music = track?.selection
        if self == .travel {
            draft.outroCard.isEnabled = true
            draft.outroCard.travelEnding = MovieTravelEnding.make(theme: .treasureMap, sources: draft.sources)
        }
        draft.beginSceneEditing(mode: .trailer)
        guard var scenes = draft.scenes else { return }
        let byID = Dictionary(uniqueKeysWithValues: draft.sources.map { ($0.id, $0) })
        let date = DateFormatter()
        date.locale = Locale(identifier: "ko_KR")
        date.calendar = Calendar(identifier: .gregorian)
        date.dateFormat = "yy. M. d. (EEE)"
        let dateCaption = date.string(from: Date())
        for index in scenes.indices {
            guard let source = byID[scenes[index].sourceID] else { continue }
            if !scenes[index].timingProtected {
                MovieDurationEditor.resize(&scenes[index], source: source, output: seconds)
            }
            if self == .travel, let trip = draft.outroCard.travelEnding {
                let labels = trip.info.topLocations ?? []
                let lines = [trip.info.dateText.isEmpty ? dateCaption : trip.info.dateText] + Array(labels)
                scenes[index].caption = TrailerCaption(text: lines.joined(separator: " · "),
                    colorHex: "#FFF3D6", column: 2, row: 1, fontName: "gowun_batang", captionSize: .large,
                    shadowColorHex: "#3F6F63", shadowOpacity: 0.5)
            } else if self == .daily || self == .golf {
                let style = CaptionStylePreset.pop
                scenes[index].caption = TrailerCaption(text: dateCaption, colorHex: style.previewTextColorHex,
                    column: 2, row: 1, fontName: style.fontName, captionSize: style.fontSize,
                    shadowColorHex: style.shadowColorHex, shadowOpacity: style.shadowOpacity)
            } else if self != .quick {
                scenes[index].caption = TrailerCaption(text: Date().formatted(.dateTime.year().month().day()))
            }
        }
        Self.applyGroups(interval: self == .travel ? 6 : self == .life ? 3 : 1, sources: draft.sources, scenes: &scenes)
        draft.scenes = scenes
        draft.total = TrailerSceneEditor.outputBodyDuration(scenes, outroLength: draft.outroCard.isEnabled ? draft.outroCard.duration : 0)

    }

    static func applyGroups(interval: Int, sources: [VideoTrailerSource], scenes: inout [TrailerEditScene]) {
        let groups = Dictionary(grouping: sources.filter { $0.isImage && $0.photoGroup != nil }, by: { $0.photoGroup! })
        var omitted: Set<Int> = []
        for photos in groups.values where interval > 1 {
            let keep = max(1, Int(ceil(Double(photos.count) / Double(interval))))
            let sorted = photos.sorted {
                if $0.imageDurationRatio != $1.imageDurationRatio { return $0.imageDurationRatio > $1.imageDurationRatio }
                return $0.id < $1.id
            }
            omitted.formUnion(sorted.dropFirst(keep).map(\.id))
        }
        for index in scenes.indices {
            guard scenes[index].manual.isEmpty,
                  !scenes[index].excluded || scenes[index].groupExcluded == true else { continue }
            let exclude = omitted.contains(scenes[index].sourceID)
            scenes[index].excluded = exclude
            scenes[index].groupExcluded = exclude ? true : nil
        }
    }
}

enum MovieSampleTrack: Int, CaseIterable, Identifiable {
    case daily = 1, travel, drama, golf, snow, baby
    var id: Int { rawValue }
    private var details: (String, String, String, Double) {
        switch self {
        case .daily: ("햇살 한 컷", "HanClipSampleLoop", "m4a", 30)
        case .travel: ("여행의 설렘", "HanClipTravelJoy", "m4a", 30)
        case .drama: ("광고 클래식 드라마", "HanClipAdClassicalDrama", "m4a", 30)
        case .golf: ("골프치러 가자", "HanClipGolfLetsGo", "m4a", 30)
        case .snow: ("지우에게 첫눈이란", "HanClipJiwooFirstSnowOriginal", "mp3", 142.762356)
        case .baby: ("베이비 워킹", "HanClipJiwooFirstSnow", "m4a", 27.368413)
        }
    }
    var selection: TrailerMusicSelection? {
        let (name, asset, ext, duration) = details
        guard let url = Bundle.main.url(forResource: asset, withExtension: ext),
              let id = UUID(uuidString: String(format: "684EED14-1202-45AF-BDEA-%012d", rawValue)) else { return nil }
        return TrailerMusicSelection(recordID: id, name: name, url: url, duration: duration, policy: .loopMusic, level: 0.75)
    }
}

enum MovieStudioShortcut: String {
    case open, aishot, quick, files, calendar, photo, search
    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "nasfinder", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path), let host = parts.host?.lowercased() else { return nil }
        self.init(rawValue: host)
    }
}
