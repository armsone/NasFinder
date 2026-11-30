import SwiftUI

/// 기획 시안의 종이·청록·테라코타 색. 어두운 모드에서는 표면과 글자의 명도 관계를 바꾼다.
enum MoviePalette {
    fileprivate static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            let rgb = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
    static let paper = color(0xf7f6f2, 0x162122)
    static let surface = color(0xfffefa, 0x243334)
    static let ink = color(0x162b2c, 0xf1f4ed)
    static let teal = color(0x195c52, 0x75bcae)
    static let terra = color(0x874725, 0xf1b992)
    static let mist = color(0xdeebe4, 0x213d39)
    static let warm = color(0xf6e6d6, 0x422f25)
    static let line = color(0xc9d1ca, 0x516260)
}

struct MovieActionCard: View {
    let title: String
    let subtitle: String
    let symbol: String
    let movie: Bool
    // Mac's redesigned workspace uses the product's 2.5× scale for card content.
    private var scale: CGFloat { MacUIScale.isMac ? 2.5 : 1 }
    var body: some View {
        VStack(alignment: .leading, spacing: 9 * scale) {
            HStack {
                Image(systemName: symbol).font(MacUIScale.isMac ? .system(size: 16 * scale, weight: .semibold) : .title2.weight(.semibold))
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption.weight(.bold)).accessibilityHidden(true)
            }.foregroundStyle(movie ? MoviePalette.terra : MoviePalette.teal)
            Text(title).font(MacUIScale.isMac ? .system(size: 15 * scale, weight: .bold) : .title3.bold()).foregroundStyle(MoviePalette.ink)
            Text(subtitle).font(MacUIScale.isMac ? .system(size: 10 * scale) : .footnote).foregroundStyle(MoviePalette.ink.opacity(0.8))
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
        .padding(MacUIScale.isMac ? 30 : 16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(movie ? MoviePalette.warm : MoviePalette.mist, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}

struct MovieActionPair<First: View, Second: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicType
    @ViewBuilder let first: () -> First
    @ViewBuilder let second: () -> Second
    var body: some View {
        if MacUIScale.isMac {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 20) {
                    first().frame(minWidth: 300)
                    second().frame(minWidth: 300)
                }
                VStack(alignment: .leading, spacing: 14) { first(); second() }
            }.fixedSize(horizontal: false, vertical: true).buttonStyle(.plain)
        } else {
            let layout = dynamicType.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
            layout { first(); second() }.fixedSize(horizontal: false, vertical: true).buttonStyle(.plain)
        }
    }
}

private enum MovieHomeStart: String, CaseIterable, Identifiable {
    case daily = "일상", golf = "골프", travel = "여행", camera = "AI샷"
    var id: Self { self }
    var preset: MoviePreset? {
        switch self { case .daily: .daily; case .golf: .golf; case .travel: .travel; case .camera: nil }
    }
    var symbol: String {
        switch self { case .daily: "sun.max.fill"; case .golf: "figure.golf"; case .travel: "airplane"; case .camera: "camera.fill" }
    }
}

struct MovieHomeStarts: View {
    @ScaledMetric(relativeTo: .body) private var minimumWidth: CGFloat = 66
    @ScaledMetric(relativeTo: .body) private var iconHeight: CGFloat = MacUIScale.isMac ? 15 * 2.5 : 22
    @ScaledMetric(relativeTo: .subheadline) private var labelHeight: CGFloat = MacUIScale.isMac ? 12 * 2.5 : 21
    @ScaledMetric(relativeTo: .body) private var macIconSize: CGFloat = 12 * 2.5
    @ScaledMetric(relativeTo: .subheadline) private var macLabelSize: CGFloat = 10 * 2.5
    @State private var start: MovieHomeStart?
    private var buttonWidth: CGFloat { MacUIScale.isMac ? max(minimumWidth, 90) : minimumWidth }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: buttonWidth), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(MovieHomeStart.allCases) { item in
                Button { start = item } label: {
                    VStack(spacing: 5) {
                        Image(systemName: item.symbol).font(MacUIScale.isMac ? .system(size: macIconSize, weight: .semibold) : .body.weight(.semibold))
                            .foregroundStyle(item == .camera ? MoviePalette.color(0x783c20, 0xffcca4) : MoviePalette.color(0x203d41, 0xe4f0ef))
                            .frame(height: iconHeight).accessibilityHidden(true)
                        Text(item.rawValue).font(MacUIScale.isMac ? .system(size: macLabelSize, weight: .semibold) : .subheadline.weight(.semibold))
                            .frame(minHeight: labelHeight)
                    }
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 7).frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(MoviePalette.color(0x162a2e, 0xf4f7f7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(MovieChromeButtonStyle()).accessibilityLabel(item.rawValue)
                .accessibilityHint(item == .camera ? "AI샷 촬영을 시작합니다" : "\(item.rawValue) 영화에 넣을 사진과 영상을 고릅니다")
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
        .fullScreenCover(item: $start) { choice in
            MovieHomeStartScreen(choice: choice, close: { start = nil })
        }
    }
}

private struct MovieChromeButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shine = pressed ? 0.08 : (scheme == .dark || contrast == .increased ? 0.16 : 0.32)
        let edge = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let face = edge.inset(by: contrast == .increased ? 2 : 1.5)
        configuration.label
            .background {
                edge.fill(LinearGradient(stops: [
                    .init(color: MoviePalette.color(0xf5f9fa, 0xc3cdd2), location: 0),
                    .init(color: MoviePalette.color(0x809297, 0x425259), location: 0.36),
                    .init(color: MoviePalette.color(0xffffff, 0x9daab1), location: 0.58),
                    .init(color: MoviePalette.color(0x778b90, 0x18282d), location: 1)
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                face.fill(LinearGradient(stops: [
                    .init(color: MoviePalette.color(0xf7fbfc, 0x46545b), location: 0),
                    .init(color: MoviePalette.color(0xdce5e8, 0x3d4b52), location: 0.45),
                    .init(color: MoviePalette.color(0xb7c6ca, 0x26343b), location: 0.49),
                    .init(color: MoviePalette.color(0xe4ecee, 0x37464c), location: 1)
                ], startPoint: .top, endPoint: .bottom))
                face.fill(LinearGradient(stops: [
                    .init(color: .clear, location: 0.04),
                    .init(color: .white.opacity(shine * 0.75), location: 0.19),
                    .init(color: .white.opacity(shine), location: 0.25),
                    .init(color: .clear, location: 0.38)
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                face.strokeBorder(.white.opacity(pressed ? 0.12 : 0.46), lineWidth: 0.6)
                if pressed { face.fill(.black.opacity(0.10)) }
            }
            .shadow(color: .black.opacity(pressed ? 0 : 0.15), radius: 1, y: 1)
    }
}

private struct MovieHomeStartScreen: View {
    let choice: MovieHomeStart
    let close: ReturnToDashboardAction
    @State private var editing: TrailerDraftEntry?

    var body: some View {
        NavigationStack {
            if let preset = choice.preset {
                LocalPhotoLibraryView(initialMode: .trailer, moviePreset: preset)
                    .toolbar(.hidden, for: .navigationBar)
            } else {
                AiShotStudioView(startInCamera: true, onExit: close) { id in
                    editing = TrailerDraftStore.shared.entries.first(where: { $0.id == id })
                }
            }
        }
        .trailerEditorCover(item: $editing) { entry in
            VideoTrailerView(items: entry.items, service: entry.service, mode: entry.mode, resuming: entry)
        }
        .environment(\.usesShellSidebar, false)
        .environment(\.returnToDashboard, close)
    }
}
