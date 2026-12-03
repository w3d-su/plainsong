import EditorKit
@testable import Plainsong
import XCTest

@MainActor
final class FrostGlassThemeAppTests: XCTestCase {
    private func makePreferences(suiteName: String) throws -> PlainsongPreferences {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return PlainsongPreferences(userDefaults: defaults)
    }

    func testFrostGlassIsABuiltInThemeWithAnAnimatedBackdrop() {
        XCTAssertEqual(MarkdownEditorTheme.frostGlass.rawValue, "frost-glass")
        XCTAssertEqual(MarkdownEditorTheme.frostGlass.displayName, "Frost Glass")
        XCTAssertTrue(MarkdownEditorTheme.frostGlass.usesAnimatedBackdrop)
        XCTAssertFalse(MarkdownEditorTheme.standard.usesAnimatedBackdrop)
        XCTAssertFalse(MarkdownEditorTheme.graphite.usesAnimatedBackdrop)
    }

    func testBackgroundAnimationPreferencePersists() throws {
        let suiteName = "PlainsongFrostGlassAnimationTests.\(UUID().uuidString)"
        let first = try makePreferences(suiteName: suiteName)
        XCTAssertTrue(first.editorThemeBackgroundAnimationEnabled)
        first.setEditorThemeBackgroundAnimationEnabled(false)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let second = PlainsongPreferences(userDefaults: defaults)
        XCTAssertFalse(second.editorThemeBackgroundAnimationEnabled)
    }
}
