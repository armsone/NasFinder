import SwiftUI

/// Project-owned text. It has no relationship to a store entitlement or an app logo.
struct MovieTextMark: Codable, Equatable, Sendable {
    var enabled = false
    var text = ""
    var column = 4
    var row = 4
    var logo: MovieLogoMark?
    var textSize: CaptionSize?
    var textColor: String?
    var fontName: String?
    var shadowColor: String?
    var shadowOpacity: Double?
    var lineSpacing: Double?
    var hasVisibleMark: Bool { caption != nil || logo?.isVisible == true }
    var rendered: Self? { hasVisibleMark ? self : nil }

    var caption: TrailerCaption? {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !content.isEmpty else { return nil }
        return TrailerCaption(text: content, colorHex: textColor ?? "#FFFFFF", column: column, row: row,
                              fontName: fontName ?? "pretendard_bold", captionSize: textSize ?? .small,
                              shadowColorHex: shadowColor ?? "#000000", shadowOpacity: shadowOpacity ?? 0.7,
                              lineSpacing: lineSpacing ?? 1)
    }
}

struct MovieTextMarkControl: View {
    @Binding var mark: MovieTextMark?
    @State private var presenting = false

    var body: some View {
        Button {
            presenting = true
        } label: {
            HStack {
                Label("작품 표시 문구", systemImage: "textformat")
                Spacer()
                Text(mark?.hasVisibleMark == true ? "사용 중" : "꺼짐").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $presenting) {
            MovieTextMarkSettings(initial: mark ?? MovieTextMark()) { mark = $0 }
        }
    }
}

private struct MovieTextMarkSettings: View {
    @State private var logoLoading = false
    @State private var draft: MovieTextMark
    let apply: (MovieTextMark) -> Void
    @Environment(\.dismiss) private var dismiss

    init(initial: MovieTextMark, apply: @escaping (MovieTextMark) -> Void) {
        _draft = State(initialValue: initial)
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            Form {
                Toggle("표시 문구 사용", isOn: $draft.enabled)
                if draft.enabled {
                    TextField("표시할 문구", text: Binding(get: { draft.text }, set: { draft.text = String($0.prefix(2000)) }), axis: .vertical)
                        .lineLimit(1...4)
                    Section {
                        MovieMarkPositionGrid(column: $draft.column, row: $draft.row)
                    } header: { Text("표시 위치") } footer: { Text("마지막 화면 카드 앞까지 미리보기와 완성 영상에 표시합니다.") }
                    DisclosureGroup("문구 서체와 색") {
                        Picker("문구 크기", selection: Binding(get: { draft.textSize ?? .small }, set: { draft.textSize = $0 })) {
                            ForEach(CaptionSize.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("서체", selection: Binding(get: { draft.fontName ?? "pretendard_bold" }, set: { draft.fontName = $0 })) {
                            ForEach(TrailerCaptionFontStore.bundledFonts + TrailerCaptionFontStore.shared.listImportedFonts()) { font in Text(font.displayName).tag(font.id) }
                        }
                        DisclosureGroup("문구 글자색") {
                            InlineColorPickerView(hexColor: Binding(get: { draft.textColor ?? "#FFFFFF" }, set: { draft.textColor = $0 }))
                        }
                        DisclosureGroup("그림자 색") {
                            InlineColorPickerView(hexColor: Binding(get: { draft.shadowColor ?? "#000000" }, set: { draft.shadowColor = $0 }))
                        }
                        Slider(value: Binding(get: { draft.shadowOpacity ?? 0.7 }, set: { draft.shadowOpacity = $0 }), in: 0...1)
                            .accessibilityLabel("문구 그림자 진하기")
                        Slider(value: Binding(get: { draft.lineSpacing ?? 1 }, set: { draft.lineSpacing = $0 }), in: 0.5...2)
                            .accessibilityLabel("문구 줄 간격")
                    }
                }
                MovieLogoOptions(logo: Binding(get: { draft.logo ?? MovieLogoMark() }, set: { draft.logo = $0 }), loading: $logoLoading)
            }
            .navigationTitle("작품 표시 문구").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("적용") { apply(draft); dismiss() }.disabled(logoLoading || (draft.enabled && draft.caption == nil) || (draft.logo?.enabled == true && draft.logo?.isVisible != true))
                }
            }
        }
    }
}
