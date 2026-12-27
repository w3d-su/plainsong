import Combine
import Foundation
import MarkdownCore
@testable import Plainsong
import XCTest

/// Draft #213 offers WYSIWYG in the layout cycle while keeping the initial layout and
/// stored opt-outs. Owner approval is still required by docs/wysiwyg-release-checklist.md D.4.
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

    func testMechanismFailureSkipsWYSIWYGWithoutPersistingAnOptOut() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(userDefaults: defaults)
        state.cycleLayoutMode()
        XCTAssertEqual(state.layoutMode, .wysiwyg)

        state.handleWYSIWYGMechanismFailure("test failure")

        XCTAssertTrue(state.preferences.experimentalWYSIWYGEnabled)
        XCTAssertFalse(state.isExperimentalWYSIWYGAvailable)
        XCTAssertEqual(state.layoutMode, .sourceOnly)
        XCTAssertEqual(MenuBarSnapshot(appState: state).layoutModeCommandTitle, "Show Preview")
        state.cycleLayoutMode()
        XCTAssertEqual(state.layoutMode, .sourcePreview)
        XCTAssertEqual(MenuBarSnapshot(appState: state).layoutModeCommandTitle, "Show Source Only")
        state.cycleLayoutMode()
        XCTAssertEqual(state.layoutMode, .sourceOnly)

        // A new registry retries the mechanism. Only the fallback layout should persist.
        XCTAssertNil(defaults.object(forKey: "Plainsong.settings.experimentalWYSIWYGEnabled"))
        let relaunched = AppState(userDefaults: defaults)
        XCTAssertEqual(relaunched.layoutMode, .sourceOnly)
        XCTAssertEqual(MenuBarSnapshot(appState: relaunched).layoutModeCommandTitle, "Show WYSIWYG")
        relaunched.cycleLayoutMode()
        XCTAssertTrue(relaunched.shouldUseWYSIWYGPresentation)
    }

    func testMechanismFailureRecoversEveryWYSIWYGWindowAndRefreshesOtherLayoutChoices() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let owner = AppState(shownSession: DocumentSession(text: "**原文**"), userDefaults: defaults)
        let sibling = owner.makeSiblingFacade(admitsFileOperations: true)
        let source = owner.makeSiblingFacade(admitsFileOperations: true)
        let preview = owner.makeSiblingFacade(admitsFileOperations: true)
        preview.setLayoutMode(.sourcePreview)
        owner.setLayoutMode(.wysiwyg)
        sibling.setLayoutMode(.wysiwyg)
        XCTAssertEqual(source.layoutModeCommandTitle, "Show WYSIWYG")
        var sourceWasNotified = false
        let observation = source.objectWillChange.sink { _ in sourceWasNotified = true }
        defer { observation.cancel() }

        sibling.handleWYSIWYGMechanismFailure("storage unavailable")

        for window in [owner, sibling] {
            XCTAssertEqual(window.layoutMode, .sourceOnly)
            XCTAssertFalse(window.shouldUseWYSIWYGPresentation)
            XCTAssertTrue(window.wysiwygFallbackMessage?.contains("storage unavailable") == true)
        }
        XCTAssertEqual(owner.shownSession.text, "**原文**")
        XCTAssertTrue(sourceWasNotified)
        XCTAssertEqual(source.layoutMode, .sourceOnly)
        XCTAssertEqual(source.layoutModeCommandTitle, "Show Preview")
        XCTAssertNil(source.wysiwygFallbackMessage)
        XCTAssertEqual(preview.layoutMode, .sourcePreview)
        XCTAssertNil(preview.wysiwygFallbackMessage)
        XCTAssertNil(defaults.object(forKey: "Plainsong.settings.experimentalWYSIWYGEnabled"))

        owner.dismissWYSIWYGFallbackMessage()
        sibling.handleWYSIWYGMechanismFailure("duplicate failure")
        XCTAssertNil(owner.wysiwygFallbackMessage)
    }

    func testSiblingCreatedAfterMechanismFailureRechecksSharedHealth() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let owner = AppState(userDefaults: defaults)
        owner.registry.isWYSIWYGMechanismHealthy = false
        defaults.set(EditorLayoutMode.wysiwyg.rawValue, forKey: AppState.layoutModeDefaultsKey)

        let sibling = owner.makeSiblingFacade(admitsFileOperations: true)

        XCTAssertEqual(sibling.layoutMode, .sourceOnly)
        XCTAssertFalse(sibling.shouldUseWYSIWYGPresentation)
        XCTAssertEqual(sibling.wysiwygFallbackMessage, unhealthyMessage)
        XCTAssertEqual(
            defaults.string(forKey: AppState.layoutModeDefaultsKey),
            EditorLayoutMode.sourceOnly.rawValue
        )
    }

    func testReopenedOwnerRechecksWYSIWYGAfterSettingsChangedWhileClosed() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let owner = AppState(userDefaults: defaults)
        XCTAssertTrue(WindowFacadeHolder(owner: owner).facade === owner)
        owner.setLayoutMode(.wysiwyg)
        KeyWindowRouter.shared.closeFacade(owner)

        owner.preferences.setExperimentalWYSIWYGEnabled(false)

        let reopened = WindowFacadeHolder(owner: owner)
        defer { KeyWindowRouter.shared.closeFacade(owner) }
        XCTAssertTrue(reopened.facade === owner)
        XCTAssertEqual(reopened.facade.layoutMode, .sourceOnly)
        XCTAssertEqual(reopened.facade.wysiwygFallbackMessage, disabledMessage)
        XCTAssertEqual(defaults.string(forKey: AppState.layoutModeDefaultsKey), EditorLayoutMode.sourceOnly.rawValue)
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
    private let unhealthyMessage =
        "WYSIWYG editor mechanism is unhealthy; falling back to source-only layout without changing source text."

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "PlainsongWYSIWYGPromotionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }
}
