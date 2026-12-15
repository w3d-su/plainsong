import Foundation
import MarkdownCore
@testable import Plainsong
import XCTest

/// WYSIWYG left Experimental (docs/wysiwyg-release-checklist.md D.4): it is a normal layout
/// choice by default, the first-launch layout is unchanged, and the Settings switch stays
/// as the kill switch, keeping an opt-out recorded before the promotion.
@MainActor
final class WYSIWYGPromotionAppStateTests: XCTestCase {
    func testWYSIWYGIsALayoutChoiceByDefaultWithoutChangingTheFirstLaunchLayout() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(userDefaults: defaults)

        XCTAssertTrue(appState.preferences.experimentalWYSIWYGEnabled)
        XCTAssertTrue(appState.isExperimentalWYSIWYGAvailable)
        XCTAssertEqual(appState.layoutMode, .sourceOnly)
        XCTAssertFalse(appState.shouldUseWYSIWYGPresentation)
        XCTAssertNil(appState.wysiwygFallbackMessage)
        XCTAssertEqual(appState.layoutModeCommandTitle, "Show WYSIWYG")

        appState.cycleLayoutMode()
        XCTAssertEqual(appState.layoutMode, .wysiwyg)
        XCTAssertTrue(appState.shouldUseWYSIWYGPresentation)

        let relaunched = AppState(userDefaults: defaults)
        XCTAssertEqual(relaunched.layoutMode, .wysiwyg)
        XCTAssertNil(relaunched.wysiwygFallbackMessage)
    }

    func testOptOutStoredBeforeThePromotionStillTurnsWYSIWYGOff() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // The Experimental-era key and value, written by an older build.
        defaults.set(false, forKey: "Plainsong.settings.experimentalWYSIWYGEnabled")
        defaults.set(EditorLayoutMode.wysiwyg.rawValue, forKey: AppState.layoutModeDefaultsKey)

        let appState = AppState(userDefaults: defaults)

        XCTAssertFalse(appState.preferences.experimentalWYSIWYGEnabled)
        XCTAssertFalse(appState.isExperimentalWYSIWYGAvailable)
        XCTAssertEqual(appState.layoutMode, .sourceOnly)
        XCTAssertTrue(appState.wysiwygFallbackMessage?.contains("WYSIWYG is turned off in Settings") == true)
        appState.cycleLayoutMode()
        XCTAssertEqual(appState.layoutMode, .sourcePreview)
        appState.cycleLayoutMode()
        XCTAssertEqual(appState.layoutMode, .sourceOnly)
    }

    func testTurningOffWYSIWYGImmediatelyRestoresSourceInEveryWYSIWYGWindow() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let owner = AppState(shownSession: DocumentSession(text: "**原文**"), userDefaults: defaults)
        let sibling = owner.makeSiblingFacade(admitsFileOperations: true)
        let preview = owner.makeSiblingFacade(admitsFileOperations: true)
        preview.setLayoutMode(.sourcePreview)
        for window in [owner, sibling] {
            window.setLayoutMode(.wysiwyg)
            XCTAssertTrue(window.shouldUseWYSIWYGPresentation)
        }

        sibling.preferences.setExperimentalWYSIWYGEnabled(false)

        for window in [owner, sibling] {
            XCTAssertEqual(window.layoutMode, .sourceOnly)
            XCTAssertFalse(window.shouldUseWYSIWYGPresentation)
            XCTAssertEqual(window.wysiwygFallbackMessage, disabledMessage)
            XCTAssertEqual(window.layoutModeCommandTitle, "Show Preview")
        }
        XCTAssertEqual(owner.shownSession.text, "**原文**")
        XCTAssertEqual(preview.layoutMode, .sourcePreview)
        XCTAssertNil(preview.wysiwygFallbackMessage)
        XCTAssertEqual(defaults.string(forKey: AppState.layoutModeDefaultsKey), EditorLayoutMode.sourceOnly.rawValue)
    }

    func testDirectWYSIWYGRequestWhileDisabledExplainsFallbackAndCanBeRetried() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(shownSession: DocumentSession(text: "[原文](url)"), userDefaults: defaults)
        state.preferences.setExperimentalWYSIWYGEnabled(false)
        XCTAssertNil(state.wysiwygFallbackMessage)

        state.setLayoutMode(.wysiwyg)

        XCTAssertEqual(state.layoutMode, .sourceOnly)
        XCTAssertEqual(state.wysiwygFallbackMessage, disabledMessage)
        XCTAssertEqual(state.shownSession.text, "[原文](url)")
        XCTAssertEqual(defaults.string(forKey: AppState.layoutModeDefaultsKey), EditorLayoutMode.sourceOnly.rawValue)
        state.preferences.setExperimentalWYSIWYGEnabled(true)
        XCTAssertEqual(state.layoutMode, .sourceOnly)
        state.setLayoutMode(.wysiwyg)
        XCTAssertTrue(state.shouldUseWYSIWYGPresentation)
        XCTAssertNil(state.wysiwygFallbackMessage)
    }

    private let disabledMessage =
        "WYSIWYG is turned off in Settings; falling back to source-only layout without changing source text."

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "PlainsongWYSIWYGPromotionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }
}
