import SwiftUI

struct AppSettingsView: View {
    let connectionCount: Int
    @ObservedObject private var screenAwakeController = ScreenAwakeController.shared
    @ObservedObject private var privacy = PrivacyMode.shared
    @AppStorage(InterfaceIconStyle.storageKey) private var iconStyleRawValue = ""
    @AppStorage(AppThemePreference.storageKey) private var selectedThemeRawValue =
        AppThemePreference.light.rawValue
    #if targetEnvironment(macCatalyst)
    @ObservedObject private var updateManager = MacDirectUpdateManager.shared
    #endif

    private var themeRefresh = ThemeRefresh()

    private var selectedTheme: AppThemePreference {
        .resolved(selectedThemeRawValue)
    }

    private var isRunningOnMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        ProcessInfo.processInfo.isiOSAppOnMac
        #endif
    }

    private enum Pane: String, CaseIterable, Identifiable {
        case appearance = "화면·테마"
        case storage = "저장공간·캐시"
        case update = "업데이트"
        case info = "앱 정보"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .appearance: return "paintpalette"
            case .storage: return "photo.stack"
            case .update: return "arrow.down.circle"
            case .info: return "info.circle"
            }
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.usesShellSidebar) private var usesShellSidebar
    @State private var selectedPane: Pane = .appearance
    @State private var cacheSnapshot: DownloadCache.Snapshot?
    @State private var isConfirmingCacheClear = false
    @State private var isClearingCache = false
    @State private var cacheClearError: String?

    private var panes: [Pane] {
        #if targetEnvironment(macCatalyst)
        Pane.allCases
        #else
        Pane.allCases.filter { $0 != .update }
        #endif
    }

    /// 실제 사용 가능한 너비로 판단한다. 좁은 Mac 창이나 분할 화면에서는 단일 목록으로 돌아간다.
    /// Mac과 앱 셸 사이드바가 있는 창은 왼쪽 사이드바 + 오른쪽 설정 두 칸이다. 설정 안에 분류 칸을 또 두지 않고
    /// 모든 분류를 오른쪽 한 페이지에 이어 보여 준다.
    private func isWide(width: CGFloat) -> Bool {
        !isRunningOnMac && !usesShellSidebar && horizontalSizeClass == .regular && width >= ui(560)
    }

    var body: some View {
        let _ = themeRefresh.theme
        let palette = selectedTheme.palette
        GeometryReader { proxy in
            if isWide(width: proxy.size.width) {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(panes) { pane in
                            Button {
                                selectedPane = pane
                            } label: {
                                Label(pane.rawValue, interfaceSystemImage: pane.icon)
                                    .font(PorcelainTypeface.font(size: 14, weight: .medium))
                                    .foregroundStyle(selectedPane == pane ? palette.onAccent : palette.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .frame(minHeight: 44)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(selectedPane == pane ? palette.solidAction : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selectedPane == pane ? .isSelected : [])
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .frame(width: ui(220))
                    .background(palette.surface)
                    Rectangle().fill(palette.border).frame(width: 1)
                    settingsList(palette: palette, showing: [selectedPane])
                        .frame(maxWidth: ui(800))
                        .frame(maxWidth: .infinity)
                }
            } else {
                if isRunningOnMac {
                    macSettingsColumns(palette: palette, width: proxy.size.width)
                } else {
                    settingsList(palette: palette, showing: panes)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .background(SkyBreezeBackground())
        .navigationTitle("설정")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(selectedTheme.isDark ? .dark : .light, for: .navigationBar)
        .tint(palette.accent)
        .task { cacheSnapshot = await DownloadCache.shared.usageSnapshot() }
        .confirmationDialog("다운로드 캐시를 비울까요?", isPresented: $isConfirmingCacheClear, titleVisibility: .visible) {
            Button("다운로드 캐시 비우기", role: .destructive) { clearDownloadCache() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("미리보기와 공유를 위해 내려받은 임시 파일을 비웁니다. 사용 중인 파일과 원격 서버의 원본은 유지합니다.")
        }
        .alert("다운로드 캐시를 모두 지우지 못했습니다", isPresented: Binding(
            get: { cacheClearError != nil },
            set: { if !$0 { cacheClearError = nil } }
        )) {
            Button("확인", role: .cancel) { cacheClearError = nil }
        } message: {
            Text(cacheClearError ?? "")
        }
    }

    private func clearDownloadCache() {
        isClearingCache = true
        Task {
            let remaining = await DownloadCache.shared.clearUnprotected()
            cacheSnapshot = remaining
            if remaining.failedCount > 0 {
                cacheClearError = "\(remaining.failedCount)개 파일을 지우지 못했습니다. "
                    + (remaining.firstErrorDescription ?? "잠시 후 다시 시도해 주세요.")
            } else if !remaining.isUsageKnown {
                cacheClearError = "캐시 상태를 확인하지 못했습니다. "
                    + (remaining.firstErrorDescription ?? "잠시 후 다시 시도해 주세요.")
            }
            isClearingCache = false
        }
    }

    /// Mac: 왼쪽 앱 사이드바는 그대로 두고 오른쪽 영역 전체 너비를 쓴다. 좁은 폭 중앙 정렬 대신 폭에 따라
    /// 1~3열로 분류를 나눠 같은 설정 섹션을 그대로 보여 준다. 열마다 필요할 때만 세로로 스크롤한다.
    @ViewBuilder
    private func macSettingsColumns(palette: AppThemePalette, width: CGFloat) -> some View {
        settingsList(palette: palette, showing: panes)
            .frame(maxWidth: .infinity)
    }

    private func settingsList(palette: AppThemePalette, showing panes: [Pane]) -> some View {
        List {
            if panes.contains(.storage) {
                storageMaintenanceSection
                    .listRowBackground(palette.surface)
            }
            if panes.contains(.appearance) {
                screenAwakeSection
                    .listRowBackground(palette.surface)
                AppIconPickerSection(compact: true)
                    .listRowBackground(palette.surface)
                privacySection
                    .listRowBackground(palette.surface)
                themePaletteSection
                    .listRowBackground(palette.surface)
            }
            if panes.contains(.info) {
                appInfoSection
                    .listRowBackground(palette.surface)
            }
        }
        .environment(\.defaultMinListRowHeight, MacUIScale.minListRowHeight)
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    #if targetEnvironment(macCatalyst)
    @ViewBuilder
    private var macUpdateContent: some View {
        settingsSubheading("Mac 업데이트", systemImage: "arrow.down.circle")

        Toggle("업데이트 자동 다운로드", isOn: $updateManager.automaticallyDownloadsUpdates)

        updateStatusView

        HStack(spacing: ui(12)) {
            updatePrimaryButton
            updateSecondaryButtons
        }

        Text("Mac용 직접 배포판에서만 사용합니다. 설치는 확인된 DMG를 연 뒤 사용자가 직접 진행합니다.")
            .font(MacUIScale.sectionNoteFont)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updateManager.state {
        case .idle:
            SettingsPanelDescription("새 버전이 있는지 확인할 수 있습니다.")
        case .checking:
            Label("업데이트 확인 중", interfaceSystemImage: "arrow.triangle.2.circlepath")
        case .latest:
            Label("최신 버전 사용 중", interfaceSystemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .available(let release):
            updateReleaseSummary(release, title: "새 버전 발견")
        case .downloading(let release, let progress, let isPaused):
            VStack(alignment: .leading, spacing: ui(8)) {
                updateReleaseSummary(release, title: isPaused ? "다운로드 일시정지" : "다운로드 중")
                ProgressView(value: progress)
                    .accessibilityValue("\(Int(progress * 100))퍼센트")
            }
        case .installReady(let release, _):
            updateReleaseSummary(release, title: "설치 준비됨")
            if updateManager.didHandoffInstaller {
                SettingsPanelDescription("DMG를 열었습니다. Finder에서 NasFinder를 설치해 주세요.")
            }
        case .error(let message, _):
            Label(message, interfaceSystemImage: "exclamationmark.triangle")
                .foregroundStyle(PorcelainMetrics.danger)
        }
    }

    private func updateReleaseSummary(_ release: DirectUpdateRelease, title: String) -> some View {
        VStack(alignment: .leading, spacing: ui(5)) {
            Text(title).font(.ui(.subheadline).weight(.semibold))
            Text("NasFinder \(release.version) · 빌드 \(release.build) · \(formattedSize(release.expectedByteCount))")
                .font(.ui(.caption))
                .foregroundStyle(.secondary)
            if let firstNote = release.releaseNotes
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .first(where: { !$0.contains(":") && !$0.isEmpty }) {
                Text(firstNote)
                    .font(.ui(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
    }

    @ViewBuilder
    private var updatePrimaryButton: some View {
        switch updateManager.state {
        case .available:
            Button("다운로드") { updateManager.downloadAvailableUpdate() }
        case .installReady:
            Button("DMG 열기") { updateManager.handoffInstaller() }
        case .error:
            Button("다시 시도") { updateManager.retry() }
        case .idle, .latest:
            Button("업데이트 확인") { updateManager.checkForUpdates() }
        case .checking, .downloading:
            EmptyView()
        }
    }

    @ViewBuilder
    private var updateSecondaryButtons: some View {
        switch updateManager.state {
        case .downloading(_, _, let isPaused):
            Button(isPaused ? "계속" : "일시정지") {
                if isPaused {
                    updateManager.resumeDownload()
                } else {
                    updateManager.pauseDownload()
                }
            }
            Button("취소", role: .cancel) { updateManager.cancelDownload() }
        case .checking:
            Button("취소", role: .cancel) { updateManager.cancelDownload() }
        default:
            EmptyView()
        }
    }

    private func formattedSize(_ byteCount: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
    #endif

    /// 프라이버시 모드 스위치. 도구 탭/사이드바 길게 누르기와 같은 동작을 키보드·포인터·손쉬운 사용으로도 쓰게 한다.
    private var privacySection: some View {
        Section {
            Toggle("비공개 모드", isOn: Binding(
                get: { privacy.isActive },
                set: { if $0 != privacy.isActive { PrivacyModeFeedback.toggle() } }
            ))
            SettingsPanelDescription(
                "켜면 비공개 항목도 보이고 새로 담는 항목은 비공개로 기록합니다. 앱을 다시 열면 꺼집니다. 설정을 길게 눌러도 전환할 수 있습니다. "
                    + PrivacyMode.honestNote
            )
        } header: {
            SettingsSectionHeader(title: "프라이버시", systemImage: "eye.slash")
        }
    }

    private var screenAwakeSection: some View {
        Section {
            Picker("화면 동작", selection: $screenAwakeController.mode) {
                ForEach(ScreenAwakeMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            SettingsPanelDescription(screenAwakeController.mode.description)
        } header: {
            SettingsSectionHeader(title: "화면 켜짐", systemImage: "sun.max")
        }
    }

    private var themePaletteSection: some View {
        Section {
            GeometryReader { geometry in
                let spacing: CGFloat = ui(8)
                let cardWidth = (geometry.size.width - spacing * 2) / 3
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: spacing), count: 3),
                    spacing: spacing
                ) {
                    ForEach(AppThemePreference.allCases) { theme in
                        themeCard(theme)
                    }
                }
            }
            .frame(height: ui(216))
            .listRowInsets(
                EdgeInsets(top: ui(10), leading: ui(12), bottom: ui(10), trailing: ui(12))
            )

            SettingsPanelDescription(
                "모든 테마는 같은 배치와 글꼴을 쓰고 색만 바뀝니다. 아이콘 스타일과 앱 아이콘은 그대로 유지됩니다."
            )

            interfaceIconStyleContent

        } header: {
            SettingsSectionHeader(title: "화면·테마", systemImage: "paintpalette")
        }
    }

    /// 설정 묶음 안의 소제목(별도 섹션이 아니라 같은 묶음 안에서 내용을 나눈다).
    private func settingsSubheading(_ title: String, systemImage: String) -> some View {
        Label(title, interfaceSystemImage: systemImage)
            .font(.ui(.footnote).weight(.semibold))
            .foregroundStyle(PorcelainMetrics.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var interfaceIconStyleContent: some View {
        let current = InterfaceIconStyle.resolved(iconStyleRawValue, theme: selectedTheme)
        settingsSubheading("아이콘 스타일", systemImage: "square.grid.2x2")

        // 승인 보드 06: 스타일마다 한 행(선택 표시 · 이름 · 설명 · 샘플 아이콘). 6개 테마 공통.
        ForEach(InterfaceIconStyle.allCases) { style in
            interfaceIconStyleRow(style, isSelected: current == style)
        }

        SettingsPanelDescription(
            "화면 테마·앱 아이콘과 따로 저장됩니다. 사진·영상·폴더 썸네일은 항상 실제 이미지를 보여 줍니다."
        )
    }

    private func interfaceIconStyleRow(_ style: InterfaceIconStyle, isSelected: Bool) -> some View {
        Button {
            iconStyleRawValue = style.rawValue
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(interfaceSystemName: isSelected ? "largecircle.fill.circle" : "circle", pointSize: 20)
                    .font(.title3)
                    .foregroundStyle(isSelected ? PorcelainMetrics.accent : PorcelainMetrics.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(style.title)
                        .font(.ui(.body).weight(.semibold))
                        .foregroundStyle(PorcelainMetrics.graphite)
                    Text(Self.interfaceIconStyleDescription(style))
                        .font(.ui(.footnote))
                        .foregroundStyle(PorcelainMetrics.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    ForEach([ThemeIconID.nas, .photos, .settings], id: \.self) { id in
                        ThemeIcon(id, style: style)
                            .frame(width: 30, height: 30)
                    }
                }
                .accessibilityHidden(true)
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(style.title) 아이콘")
        .accessibilityValue(isSelected ? "선택됨" : "선택 안 됨")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private static func interfaceIconStyleDescription(_ style: InterfaceIconStyle) -> String {
        switch style {
        case .simple: "간결한 선으로 구성된 라인 스타일"
        case .solid: "명확하고 단단한 면의 플랫 스타일"
        case .dimension: "부드러운 입체감의 모던 스타일"
        case .realistic: "실제 질감을 표현한 현실적인 스타일"
        }
    }

    private func themeCard(_ theme: AppThemePreference) -> some View {
        let isSelected = selectedTheme == theme
        return Button {
            withAnimation(.easeInOut(duration: 0.20)) {
                selectedThemeRawValue = theme.rawValue
            }
        } label: {
            VStack(alignment: .leading, spacing: ui(7)) {
                HStack {
                    ByungkiThemeGlyph(theme: theme, size: ui(18), tintColor: themePreviewForeground(theme))
                    Spacer(minLength: 0)
                    if isSelected {
                        Image(interfaceSystemName: "checkmark.circle.fill", pointSize: 12)
                            .font(.ui(.caption))
                    }
                }
                .foregroundStyle(themePreviewForeground(theme))

                Spacer(minLength: 0)

                Text(theme.title)
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(themePreviewForeground(theme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)

                HStack(spacing: ui(3)) {
                    ForEach(Array(ThemeServicePalette.colors(for: theme).prefix(4).enumerated()), id: \.offset) { _, color in
                        Circle().fill(color).frame(width: ui(5), height: ui(5))
                    }
                }
            }
            .padding(ui(9))
            .frame(height: ui(104))
            .background {
                ThemePreviewBackground(theme: theme)
                    .clipShape(RoundedRectangle(cornerRadius: ui(12)))
            }
            .overlay {
                RoundedRectangle(cornerRadius: ui(12))
                    .stroke(
                        isSelected ? SkyBreezeTheme.accent : Color.secondary.opacity(0.18),
                        lineWidth: isSelected ? 1.5 : 0.5
                    )
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.title) 테마")
        .accessibilityValue(isSelected ? "선택됨" : "선택 안 됨")
    }

    private func themePreviewForeground(_ theme: AppThemePreference) -> Color {
        theme.palette.text
    }

    private var filesAppIntegrationSection: some View {
        Section {
            Text(
                connectionCount == 0
                    ? "먼저 NAS 또는 SFTP 연결을 추가해 주세요."
                    : "현재 저장된 원격 위치 \(connectionCount)개를 Apple 파일 앱에서도 열 수 있습니다."
            )
            .font(.ui(.body))
            .foregroundStyle(PorcelainMetrics.graphite)

            SettingsIntegrationStep(number: 1, text: "Apple 파일 앱을 열고 ‘탐색’을 선택합니다.")
            SettingsIntegrationStep(number: 2, text: "오른쪽 위의 더 보기(…)에서 ‘편집’을 선택합니다.")
            SettingsIntegrationStep(number: 3, text: "‘위치’에서 NasFinder의 서버 이름을 켭니다.")
            SettingsIntegrationStep(number: 4, text: "서버 이름을 선택해 원격 파일을 엽니다.")

            SettingsPanelDescription(
                "SFTP는 파일 작업을 지원하며, Synology 위치는 열기와 내려받기를 지원합니다."
            )
        } header: {
            SettingsSectionHeader(title: "Apple 파일 앱 연동", systemImage: "folder")
        }
    }

    private var storageMaintenanceSection: some View {
        Section {
            let homeURL = URL(fileURLWithPath: NSHomeDirectory())
            let values = try? homeURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
            let total = Int64(values?.volumeTotalCapacity ?? 0)
            let available = values?.volumeAvailableCapacityForImportantUsage ?? 0
            let formatter: ByteCountFormatter = {
                let f = ByteCountFormatter()
                f.countStyle = .file
                return f
            }()
            HStack {
                Text("기기 전체 공간")
                Spacer()
                Text(total > 0 ? formatter.string(fromByteCount: total) : "확인 불가")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("사용 가능 공간")
                Spacer()
                Text(available > 0 ? formatter.string(fromByteCount: available) : "확인 불가")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("현재 사용량")
                Spacer()
                Text(cacheSnapshot.map { $0.isUsageKnown ? formatter.string(fromByteCount: $0.byteCount) : "확인 불가" } ?? "확인 중")
                    .foregroundStyle(.secondary)
            }
            if let snapshot = cacheSnapshot, snapshot.isUsageKnown, snapshot.retainedCount > 0 {
                let retained = snapshot.retainedCount
                SettingsPanelDescription("사용 중인 파일 \(retained)개는 비우지 않고 유지합니다.")
            }
            Button("다운로드 캐시 비우기", role: .destructive) {
                isConfirmingCacheClear = true
            }
            .disabled(isClearingCache)
            SettingsPanelDescription("내려받은 임시 파일은 7일이 지나거나 512MB를 넘으면 오래된 것부터 자동으로 정리됩니다.")
        } header: {
            SettingsSectionHeader(title: "저장공간·캐시", systemImage: "nf.storage")
        }
    }

    private var appInfoSection: some View {
        Section {
            settingsSubheading("앱 정보", systemImage: "info.circle")

            LabeledContent {
                Text(appVersion)
                    .font(.ui(.body))
                    .foregroundStyle(.secondary)
            } label: {
                Text("버전")
                    .font(.ui(.body))
                    .foregroundStyle(selectedTheme.palette.text)
            }

            LabeledContent {
                Text(appBuild)
                    .font(.ui(.body))
                    .foregroundStyle(.secondary)
            } label: {
                Text("빌드")
                    .font(.ui(.body))
                    .foregroundStyle(selectedTheme.palette.text)
            }

            #if targetEnvironment(macCatalyst)
            macUpdateContent
            #endif
            openSourceContent
            creatorContent
        } header: {
            SettingsSectionHeader(title: "앱 정보·업데이트", systemImage: "info.circle")
        }
    }

    private var appVersion: String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return version
        }
        return "-"
    }

    private var appBuild: String {
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !build.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return build
        }
        return "-"
    }

    @ViewBuilder
    private var openSourceContent: some View {
            settingsSubheading("오픈 소스", systemImage: "chevron.left.forwardslash.chevron.right")

            VStack(alignment: .leading, spacing: ui(5)) {
                Text("VLCKit 4.0.0a23")
                    .font(.ui(.body))
                Text("일부 호환 영상 재생에 VideoLAN의 VLCKit을 사용합니다. VLCKit은 GNU LGPL 2.1 이상으로 제공됩니다.")
                    .font(.ui(.caption))
                    .foregroundStyle(PorcelainMetrics.secondary)
            }

            Link(
                "라이선스 보기",
                destination: URL(string: "https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html")!
            )
            Link(
                "VLCKit 소스 코드",
                destination: URL(string: "https://github.com/videolan/vlckit/tree/4.0.0-a23")!
            )
    }

    @ViewBuilder
    private var creatorContent: some View {
            settingsSubheading("만든 사람", systemImage: "person.crop.circle")

            Link(
                destination: URL(string: "https://github.com/armsone")!
            ) {
                Label("GitHub · armsone", interfaceSystemImage: "link")
            }
            .accessibilityLabel("만든 사람 GitHub, armsone")

            SettingsPanelDescription("NasFinder를 만든 사람의 GitHub입니다.")
    }

}

/// 테마 카드 미리보기: 그 테마의 바탕·표면·채운 단추 색만 보여 준다(장식 없음).
private struct ThemePreviewBackground: View {
    let theme: AppThemePreference

    var body: some View {
        let palette = theme.palette
        ZStack(alignment: .bottomTrailing) {
            palette.background
            RoundedRectangle(cornerRadius: ui(6), style: .continuous)
                .fill(palette.solidAction)
                .frame(width: ui(28), height: ui(14))
                .padding(ui(9))
        }
        .overlay {
            RoundedRectangle(cornerRadius: ui(12))
                .stroke(palette.border, lineWidth: 0.5)
        }
    }
}

private struct SettingsIntegrationStep: View {
    let number: Int
    let text: String
    private var themeRefresh = ThemeRefresh()

    var body: some View {
        let _ = themeRefresh.theme
        HStack(alignment: .top, spacing: ui(10)) {
            Text(number, format: .number)
                .font(.ui(.caption2).weight(.bold))
                .foregroundStyle(PorcelainMetrics.onAccent)
                .frame(width: ui(22), height: ui(22))
                .background(PorcelainMetrics.solidAction, in: Circle())

            Text(text)
                .font(.ui(.body))
                .foregroundStyle(PorcelainMetrics.graphite)
        }
        .accessibilityElement(children: .combine)
    }
}
