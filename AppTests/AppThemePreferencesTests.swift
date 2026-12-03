import AppKit
import EditorKit
@testable import Plainsong
import XCTest

@MainActor
final class AppThemePreferencesTests: XCTestCase {
    func testAppThemeDefaultsAndRegistryContract() {
        let defaults = makeIsolatedDefaults()
        let preferences = PlainsongPreferences(userDefaults: defaults)

        XCTAssertEqual(preferences.appThemeID, .standard)
        XCTAssertTrue(preferences.themeAnimationsEnabled)
        XCTAssertTrue(preferences.activeAppTheme.isStandard)
        XCTAssertNil(preferences.effectiveEditorSyntaxPreset)
        XCTAssertEqual(preferences.effectivePreviewThemeIdentifier, "system")
        XCTAssertEqual(
            AppThemeRegistry.allThemes.map(\.id),
            [.standard, .asciiFrost, .asciiFrostDark, .asciiFrostLight]
        )

        let obsidian = AppThemeRegistry.definition(for: .asciiFrostDark)
        XCTAssertEqual(obsidian.preferredNSAppearanceName, .darkAqua)
        XCTAssertEqual(obsidian.preferredColorScheme, .dark)
        XCTAssertEqual(obsidian.editorSyntaxPreset, .asciiFrost)
        XCTAssertEqual(obsidian.previewThemeIdentifier, "ascii-frost-dark")
        XCTAssertTrue(obsidian.usesFrostedWindowChrome)
        XCTAssertTrue(obsidian.usesASCIIChrome)
        XCTAssertTrue(obsidian.supportsAnimation)

        let glacier = AppThemeRegistry.definition(for: .asciiFrostLight)
        XCTAssertEqual(glacier.preferredNSAppearanceName, .aqua)
        XCTAssertEqual(glacier.preferredColorScheme, .light)
        XCTAssertEqual(glacier.previewThemeIdentifier, "ascii-frost-light")

        let adaptive = AppThemeRegistry.definition(for: .asciiFrost)
        XCTAssertNil(adaptive.preferredNSAppearanceName)
        XCTAssertNil(adaptive.preferredColorScheme)
        XCTAssertEqual(adaptive.previewThemeIdentifier, "ascii-frost")
    }

    func testAppThemeAndAnimationsPersistAcrossReload() {
        let suiteName = "PlainsongAppThemePersistence.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("expected isolated UserDefaults")
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = PlainsongPreferences(userDefaults: defaults)
        first.setAppTheme(.asciiFrostDark)
        first.setThemeAnimationsEnabled(false)

        XCTAssertEqual(first.effectiveEditorSyntaxPreset, .asciiFrost)
        XCTAssertEqual(first.effectivePreviewThemeIdentifier, "ascii-frost-dark-static")
        XCTAssertTrue(first.effectiveEditorAppearanceID.contains(AppThemeID.asciiFrostDark.rawValue))
        XCTAssertEqual(defaults.string(forKey: PlainsongPreferences.Keys.appTheme), "ascii-frost-dark")
        XCTAssertEqual(defaults.object(forKey: PlainsongPreferences.Keys.themeAnimationsEnabled) as? Bool, false)

        let reloaded = PlainsongPreferences(userDefaults: defaults)
        XCTAssertEqual(reloaded.appThemeID, .asciiFrostDark)
        XCTAssertFalse(reloaded.themeAnimationsEnabled)
        XCTAssertEqual(reloaded.effectivePreviewThemeIdentifier, "ascii-frost-dark-static")

        reloaded.setThemeAnimationsEnabled(true)
        XCTAssertEqual(reloaded.effectivePreviewThemeIdentifier, "ascii-frost-dark")

        reloaded.setAppTheme(.standard)
        XCTAssertNil(reloaded.effectiveEditorSyntaxPreset)
        XCTAssertEqual(reloaded.effectivePreviewThemeIdentifier, reloaded.previewTheme.rawValue)
    }

    func testASCIIFrostOverridesEffectiveEditorAndPreviewWithoutMutatingSavedLegacySettings() {
        let defaults = makeIsolatedDefaults()
        let preferences = PlainsongPreferences(userDefaults: defaults)
        preferences.setEditorTheme(.graphite)
        preferences.setPreviewTheme(.light)

        preferences.setAppTheme(.asciiFrost)
        XCTAssertEqual(preferences.editorTheme, .graphite)
        XCTAssertEqual(preferences.previewTheme, .light)
        XCTAssertEqual(preferences.effectiveEditorSyntaxPreset, .asciiFrost)
        XCTAssertEqual(
            preferences.effectiveEditorSyntaxTheme.textColor,
            MarkdownSyntaxTheme.preset(.asciiFrost).textColor
        )
        XCTAssertEqual(preferences.effectivePreviewThemeIdentifier, "ascii-frost")

        preferences.setAppTheme(.standard)
        XCTAssertEqual(preferences.editorTheme, .graphite)
        XCTAssertEqual(preferences.previewTheme, .light)
        XCTAssertNil(preferences.effectiveEditorSyntaxPreset)
        XCTAssertEqual(
            preferences.effectiveEditorSyntaxTheme.listMarkerColor,
            MarkdownSyntaxTheme.graphite.listMarkerColor
        )
        XCTAssertEqual(preferences.effectivePreviewThemeIdentifier, "light")
    }

    func testMenuBarSnapshotTracksAppThemeAndAnimationsChanges() {
        let defaults = makeIsolatedDefaults()
        let appState = AppState(shouldRestoreLastOpenedFile: false, userDefaults: defaults)
        let menuBarState = MenuBarState(appState: appState)

        XCTAssertEqual(menuBarState.snapshot.appThemeID, .standard)
        XCTAssertTrue(menuBarState.snapshot.themeAnimationsEnabled)

        appState.preferences.setAppTheme(.asciiFrostLight)
        appState.preferences.setThemeAnimationsEnabled(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(menuBarState.snapshot.appThemeID, .asciiFrostLight)
        XCTAssertFalse(menuBarState.snapshot.themeAnimationsEnabled)
    }

    func testInvalidStoredAppThemeFallsBackToStandard() {
        let defaults = makeIsolatedDefaults()
        defaults.set("nonexistent-theme", forKey: PlainsongPreferences.Keys.appTheme)
        let preferences = PlainsongPreferences(userDefaults: defaults)
        XCTAssertEqual(preferences.appThemeID, .standard)
        XCTAssertTrue(preferences.activeAppTheme.isStandard)
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "PlainsongAppThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}
