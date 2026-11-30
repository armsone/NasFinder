import SwiftUI
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

@main
struct NasFinderApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var connectionStore = ConnectionStore()
    @StateObject private var inboxStore = SharedInboxStore()
    @StateObject private var favoriteStore = FavoriteStore()
    @StateObject private var browserFavoritesStore = BrowserFavoritesStore()
    @StateObject private var screenAwakeController = ScreenAwakeController.shared
    @StateObject private var webHardServerController = WebHardServerController()
    @StateObject private var foregroundReturnReset = ForegroundReturnResetCoordinator.shared
    @AppStorage(AppThemePreference.storageKey) private var selectedThemeRawValue =
        AppThemePreference.light.rawValue
    @AppStorage("appIconBeforeEnamel.v1") private var appIconBeforeEnamelRawValue =
        AppIconChoice.blueNAS.rawValue
    @State private var themeIconError: String?

    private var selectedTheme: AppThemePreference {
        .resolved(selectedThemeRawValue)
    }

    init() {
        PorcelainActivation.applyOnce()
        JarvisShellActivation.applyOnce()
        MacUIScale.applyBarAppearance()
    }

    var body: some Scene {
        // Build synchronously: the lazy scene builder can run off MainActor on redraw.
        WindowGroup(content: {
            adaptiveRootView
        })
        #if targetEnvironment(macCatalyst)
        .commands { MacWindowNavigationCommands() }
        #endif
    }

    private var isRunningOnMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        ProcessInfo.processInfo.isiOSAppOnMac
        #endif
    }

    @ViewBuilder
    private var adaptiveRootView: some View {
        if isRunningOnMac {
            GeometryReader { _ in
                configuredRootView
                    .font(.ui(.body))
                    .environment(\.defaultMinListRowHeight, MacUIScale.minListRowHeight)
                    .environment(\.dynamicTypeSize, MacUIScale.dynamicTypeSize)
                    .controlSize(.regular)
                    .onAppear {
                        MacUIScale.applyWindowSizeRestrictions()
                        MacUIScale.applyWindowInterfaceStyle(isDark: selectedTheme.isDark)
                    }
                    .onChange(of: selectedThemeRawValue) { _, _ in
                        MacUIScale.applyWindowInterfaceStyle(isDark: selectedTheme.isDark)
                    }
            }
        } else {
            // 글꼴을 따로 주지 않은 앱 글자도 Mac과 같은 공통 본문 글꼴(Pretendard)을 쓴다.
            configuredRootView
                .font(.ui(.body))
        }
    }

    private var configuredRootView: some View {
        AppShellView()
                .environmentObject(connectionStore)
                .environmentObject(inboxStore)
                .environmentObject(favoriteStore)
                .environmentObject(browserFavoritesStore)
                .environmentObject(webHardServerController)
                .tint(SkyBreezeTheme.accent)
                .preferredColorScheme(selectedTheme.preferredColorScheme)
                .onChange(of: selectedThemeRawValue, initial: true) { _, newRawValue in
                    MacUIScale.applyNavigationBarTheme(.resolved(newRawValue))
                }
                .alert("아이콘을 변경할 수 없습니다", isPresented: themeIconErrorBinding) {
                    Button("확인", role: .cancel) { themeIconError = nil }
                } message: {
                    Text(themeIconError ?? "잠시 후 다시 시도해 주세요.")
                }
                .task {
                    // 작업대를 먼저 열어 예전 영상 재료 메타데이터가 '기존 재료' 포켓으로 한 번 옮겨지게 한다(파일은 건드리지 않는다).
                    _ = WorkbenchStore.shared
                    await FileProviderThumbnailCache.shared.migrateExistingCachesIfNeeded()
                    browserFavoritesStore.importPendingSharedArchives()
                    inboxStore.reload()
                    ShareIntentCoordinator.shared.consumeOnForeground(router: AppShellRouter.shared)
                    #if os(iOS) && !targetEnvironment(macCatalyst)
                    if !ProcessInfo.processInfo.isiOSAppOnMac {
                        WidgetCenter.shared.reloadTimelines(ofKind: "com.armsone.nasfinder.lock-screen")
                    }
                    #endif
                    #if targetEnvironment(macCatalyst)
                    MacDirectUpdateManager.shared.checkAtStartupIfNeeded()
                    #endif
                }
                .onOpenURL { url in
                    if let shortcut = MovieStudioShortcut(url: url) {
                        AppShellRouter.shared.openStudioShortcut(shortcut)
                        return
                    }
                    if ShareIntentCoordinator.parse(url) != nil {
                        ShareIntentCoordinator.shared.handle(url, router: AppShellRouter.shared)
                        return
                    }
                    Task {
                        if BrowserFavoritesStore.isFavoritesFile(url) {
                            do {
                                try await browserFavoritesStore.importExternalFile(url)
                            } catch {
                                browserFavoritesStore.errorMessage =
                                    "즐겨찾기 파일을 가져오지 못했습니다: \(error.localizedDescription)"
                            }
                        } else {
                            let importedFavorites =
                                browserFavoritesStore.importPendingSharedArchives()
                            inboxStore.reload()
                            if !importedFavorites || !inboxStore.records.isEmpty {
                                await inboxStore.handleOpenURL(url)
                            }
                        }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    // Returning from the background resets to the dashboard
                    // before activation work so routed inbox/deep-link state
                    // set during activation is not discarded by the reset.
                    foregroundReturnReset.scenePhaseDidChange(phase)
                    guard phase == .active else { return }
                    browserFavoritesStore.importPendingSharedArchives()
                    inboxStore.sceneDidBecomeActive()
                    ShareIntentCoordinator.shared.consumeOnForeground(router: AppShellRouter.shared)
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    screenAwakeController.updateAppIsActive(phase == .active)
                    if phase != .active {
                        webHardServerController.applicationDidEnterBackground()
                    }
                }
    }

    private var themeIconErrorBinding: Binding<Bool> {
        Binding(
            get: { themeIconError != nil },
            set: { if !$0 { themeIconError = nil } }
        )
    }

    private func synchronizeAppIcon(from oldRawValue: String, to newRawValue: String) {
        // On a Mac (Designed for iPad) the theme applies through AppStorage
        // as usual, but exit before even reading the unsupported
        // alternate-icon API and never raise an alert.
        guard !AppIconAvailabilityPolicy.isIOSAppOnMac else { return }

        let currentIcon = AppIconChoice.current(
            alternateIconName: UIApplication.shared.alternateIconName
        )
        guard let synchronization = AppIconAvailabilityPolicy.themeSynchronization(
            from: AppThemePreference.resolved(oldRawValue),
            to: AppThemePreference.resolved(newRawValue),
            currentIcon: currentIcon,
            iconBeforeEnamel: AppIconChoice(rawValue: appIconBeforeEnamelRawValue),
            isIOSAppOnMac: AppIconAvailabilityPolicy.isIOSAppOnMac
        ) else {
            return
        }

        if synchronization.remembersCurrentIcon {
            appIconBeforeEnamelRawValue = currentIcon.rawValue
        }

        AppIconChoice.apply(synchronization.icon) { errorMessage in
            themeIconError = errorMessage
        }
    }
}

#if targetEnvironment(macCatalyst)
struct MacWindowNavigation {
    let select: @MainActor (AppTab) -> Void
}

private struct MacWindowNavigationKey: FocusedValueKey {
    typealias Value = MacWindowNavigation
}

extension FocusedValues {
    var nasFinderWindowNavigation: MacWindowNavigation? {
        get { self[MacWindowNavigationKey.self] }
        set { self[MacWindowNavigationKey.self] = newValue }
    }
}

private struct MacWindowNavigationCommands: Commands {
    @FocusedValue(\.nasFinderWindowNavigation) private var navigation

    var body: some Commands {
        CommandMenu("이동") {
            destination(.home, "1")
            destination(.finder, "2")
            destination(.video, "3")
            destination(.tools, "4")
            destination(.workbench, "5")
        }
    }

    private func destination(_ tab: AppTab, _ key: KeyEquivalent) -> some View {
        Button(tab.title) { navigation?.select(tab) }
            .keyboardShortcut(key, modifiers: .command)
            .disabled(navigation == nil)
    }
}
#endif
