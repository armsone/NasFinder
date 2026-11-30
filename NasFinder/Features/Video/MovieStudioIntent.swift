import AppIntents

enum MovieStudioDestination: String, AppEnum {
    case quick, aishot, photo, calendar, files, search
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "영화 도구" }
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [.quick: "퀵 무비", .aishot: "AiShot 촬영", .photo: "사진 고르기", .calendar: "촬영 달력", .files: "파일 고르기", .search: "음악 검색"]
    }
}

struct OpenMovieStudioIntent: AppIntent {
    static var title: LocalizedStringResource { "영화 도구 열기" }
    static var openAppWhenRun: Bool { true }
    @Parameter(title: "도구", default: .quick) var destination: MovieStudioDestination

    @MainActor func perform() async throws -> some IntentResult {
        if let shortcut = MovieStudioShortcut(rawValue: destination.rawValue) {
            AppShellRouter.shared.openStudioShortcut(shortcut)
        }
        return .result()
    }
}

struct MovieStudioShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenMovieStudioIntent(), phrases: ["\(.applicationName) 영화 도구 열기"],
                    shortTitle: "영화 도구", systemImageName: "film.stack")
    }
}


#if !targetEnvironment(macCatalyst)
import UIKit

@MainActor
final class MovieShortcutAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { _ = Self.handle(item) }
        let configuration = UISceneConfiguration(name: session.configuration.name, sessionRole: session.role)
        configuration.delegateClass = MovieShortcutSceneDelegate.self
        return configuration
    }

    static func handle(_ item: UIApplicationShortcutItem) -> Bool {
        let namespace = "com.armsone.nasfinder."
        guard item.type.hasPrefix(namespace), let shortcut = MovieStudioShortcut(rawValue: String(item.type.dropFirst(namespace.count))) else { return false }
        AppShellRouter.shared.openStudioShortcut(shortcut)
        return true
    }
}

@MainActor
final class MovieShortcutSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(MovieShortcutAppDelegate.handle(shortcutItem))
    }
}
#endif
