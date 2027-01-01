import SwiftUI
import XCTest
@testable import NasFinder

final class AppThemePreferenceTests: XCTestCase {
    func testNilAndSystemStoredThemeFallBackToAuto() {
        XCTAssertEqual(AppThemePreference.resolved(nil), .auto)
        XCTAssertEqual(AppThemePreference.resolved("system"), .auto)
    }

    func testUnknownStoredThemeFallsBackToAuto() {
        XCTAssertEqual(AppThemePreference.resolved("removed-theme"), .auto)
        XCTAssertEqual(AppThemePreference.resolved("removed-theme").title, "자동")
    }

    func testAllSelectableThemesHaveStableUniqueValues() {
        XCTAssertEqual(AppThemePreference.allCases.count, 4)
        XCTAssertEqual(
            Set(AppThemePreference.allCases.map(\.rawValue)).count,
            AppThemePreference.allCases.count
        )
        XCTAssertEqual(
            AppThemePreference.allCases.map(\.rawValue),
            ["auto", "light", "night", "ultron"]
        )
    }

    func testShortTapCyclesLightNightUltronAndAutoStartsAtLight() {
        XCTAssertEqual(AppThemePreference.auto.next, .light)
        let quick: [AppThemePreference] = [.light, .night, .ultron]
        for (index, theme) in quick.enumerated() {
            XCTAssertEqual(theme.next, quick[(index + 1) % quick.count])
        }
    }

    func testAutomaticThemeFollowsSystemAppearanceAndManualThemesStayFixed() {
        XCTAssertEqual(AppThemePreference.auto.resolved(systemIsLight: true), .light)
        XCTAssertEqual(AppThemePreference.auto.resolved(systemIsLight: false), .night)
        for theme in [AppThemePreference.light, .night, .ultron] {
            XCTAssertEqual(theme.resolved(systemIsLight: true), theme)
            XCTAssertEqual(theme.resolved(systemIsLight: false), theme)
        }
        XCTAssertEqual(AppThemePreference.auto.title, "자동")
    }

    func testLegacyThemeValuesMigrateToCurrentThemes() {
        XCTAssertEqual(AppThemePreference.resolved("friday"), .light)
        XCTAssertEqual(AppThemePreference.resolved("medium"), .light)
        XCTAssertEqual(AppThemePreference.resolved("bkstyle"), .light)
        XCTAssertEqual(AppThemePreference.resolved("jarvis"), .night)
        XCTAssertEqual(AppThemePreference.resolved("dark"), .night)
        XCTAssertEqual(AppThemePreference.resolved("night"), .night)
        XCTAssertEqual(AppThemePreference.resolved("ultron"), .ultron)
    }

    func testRemovedThemeTitleFallsBackAndServicePaletteStaysExtensible() {
        XCTAssertEqual(AppThemePreference.resolved("digitalRain"), .light)
        XCTAssertEqual(AppThemePreference.resolved("digitalRain").title, "라이트")
        XCTAssertEqual(ThemeServicePalette.colors(for: .resolved("digitalRain")).count, 4)
        _ = ThemeServicePalette.color(
            forServiceIdentifier: "future.cloud.provider",
            theme: .resolved("digitalRain")
        )
    }

    func testServicePaletteHasStableRecognizableBadgeLetters() {
        let expectedLetters = [
            "synology": "N",
            "sftp": "S",
            "smb": "M",
            "webDAV": "W",
            "ftp": "F",
            "dropbox": "D",
            "oneDrive": "O",
            "googleDrive": "G",
            "webHard": "H",
        ]

        XCTAssertEqual(
            Set(expectedLetters.keys),
            Set(ThemeServicePalette.supportedServiceIdentifiers)
        )
        XCTAssertEqual(Set(expectedLetters.values).count, expectedLetters.count)
        for (identifier, letter) in expectedLetters {
            XCTAssertEqual(
                ThemeServicePalette.badgeLetter(forServiceIdentifier: identifier),
                letter
            )
        }
    }

    func testServiceBadgeColorsRemainReadableAcrossThemes() {
        for theme in AppThemePreference.allCases {
            for identifier in ThemeServicePalette.supportedServiceIdentifiers {
                let style = ThemeServicePalette.style(
                    forServiceIdentifier: identifier,
                    theme: theme
                )
                XCTAssertGreaterThanOrEqual(
                    style.foregroundContrastRatio,
                    4.5,
                    "\(identifier) badge should remain readable in \(theme.rawValue)"
                )
            }
        }
    }

    func testBrandBaseColorsStayStableInDayTheme() {
        XCTAssertEqual(
            ThemeServicePalette.style(forServiceIdentifier: "synology", theme: .resolved("day")),
            ThemeServiceStyle(hex: 0x0067E6)
        )
        XCTAssertEqual(
            ThemeServicePalette.style(forServiceIdentifier: "oneDrive", theme: .resolved("day")),
            ThemeServiceStyle(hex: 0x0078D4)
        )
        XCTAssertEqual(
            ThemeServicePalette.style(forServiceIdentifier: "dropbox", theme: .resolved("day")),
            ThemeServiceStyle(hex: 0x0061FF)
        )
    }

    func testThemeColorSchemesMatchTheirIntendedContrast() {
        XCTAssertEqual(AppThemePreference.light.preferredColorScheme, .light)
        XCTAssertEqual(AppThemePreference.night.preferredColorScheme, .dark)
        XCTAssertEqual(AppThemePreference.ultron.preferredColorScheme, .dark)
        XCTAssertEqual(AppThemePreference.resolved("night").preferredColorScheme, .dark)
        XCTAssertEqual(
            AppThemePreference.auto.resolved(systemIsLight: true).preferredColorScheme,
            .light
        )
        XCTAssertEqual(
            AppThemePreference.auto.resolved(systemIsLight: false).preferredColorScheme,
            .dark
        )
    }

    func testUltronPaletteMatchesSpecifiedColors() {
        let palette = AppThemePreference.ultron.palette
        XCTAssertEqual(palette.backgroundHex, 0x121316)
        XCTAssertEqual(palette.surfaceHex, 0x202328)
        XCTAssertEqual(palette.elevatedHex, 0x1A1C20)
        XCTAssertEqual(palette.borderHex, 0x2B2E34)
        XCTAssertEqual(palette.textHex, 0xE6E7EA)
        XCTAssertEqual(palette.secondaryHex, 0x8E929B)
        XCTAssertEqual(palette.accentHex, 0xF2566A)
        XCTAssertEqual(palette.pressedHex, 0x272A30)
        XCTAssertEqual(palette.onAccentHex, 0x1A0508)
        XCTAssertEqual(palette.mutedHex, 0xB8BBC2)
    }

    func testLightAndNightPalettesMatchSpecifiedColors() {
        let light = AppThemePreference.light.palette
        XCTAssertEqual(
            [light.backgroundHex, light.elevatedHex, light.textHex, light.accentHex],
            [0xF7EFE3, 0xFFFAF1, 0x2A1F16, 0x9A4A12]
        )
        let night = AppThemePreference.night.palette
        XCTAssertEqual(
            [night.backgroundHex, night.elevatedHex, night.textHex, night.accentHex],
            [0x0C1420, 0x121C2B, 0xE3EDF7, 0x4CC2E6]
        )
    }

    @MainActor
    func testSystemAppearanceSwitchesImmediatelyWhileRunning() {
        let appearance = SystemAppearance()
        appearance.apply(.dark)
        XCTAssertFalse(appearance.isLight)
        appearance.apply(.light)
        XCTAssertTrue(appearance.isLight)
    }

    func testFreshInstallKeepsAutomaticThemeThroughOneTimeActivations() throws {
        let suiteName = "AppThemePreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PorcelainActivation.applyOnce(defaults: defaults)
        JarvisShellActivation.applyOnce(defaults: defaults)

        XCTAssertNil(defaults.string(forKey: AppThemePreference.storageKey))
        XCTAssertEqual(
            AppThemePreference.resolved(defaults.string(forKey: AppThemePreference.storageKey)),
            .auto
        )
    }

    func testJarvisShellActivationAppliesOnceAndKeepsLaterChoice() throws {
        let suiteName = "AppThemePreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(AppThemePreference.light.rawValue, forKey: AppThemePreference.storageKey)

        JarvisShellActivation.applyOnce(defaults: defaults)
        XCTAssertEqual(
            defaults.string(forKey: AppThemePreference.storageKey),
            AppThemePreference.night.rawValue
        )

        defaults.set(AppThemePreference.auto.rawValue, forKey: AppThemePreference.storageKey)
        JarvisShellActivation.applyOnce(defaults: defaults)
        XCTAssertEqual(
            defaults.string(forKey: AppThemePreference.storageKey),
            AppThemePreference.auto.rawValue,
            "첫 적용 뒤 사용자가 고른 테마는 다시 덮어쓰지 않습니다."
        )
    }
}
