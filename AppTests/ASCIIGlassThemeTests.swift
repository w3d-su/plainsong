import AppKit
import EditorKit
@testable import Plainsong
import XCTest

@MainActor
final class ASCIIGlassThemeTests: XCTestCase {
    func testASCIIGlassPreviewUsesThePhosphorTheme() {
        let preferences = makePreferences()
        preferences.setEditorTheme(.asciiGlass)
        XCTAssertTrue(preferences.showsASCIIGlassBackdrop)
        XCTAssertEqual(preferences.previewDocumentTheme, "ascii-glass")
        XCTAssertEqual(preferences.previewTheme, .system)
    }

    func testAnimationPreferenceDoesNotReplaceThePreviewTheme() {
        let preferences = makePreferences()
        preferences.setEditorTheme(.asciiGlass)
        preferences.setAnimatesThemeBackground(false)
        XCTAssertFalse(preferences.animatesThemeBackground)
        XCTAssertEqual(preferences.previewDocumentTheme, "ascii-glass")
        XCTAssertFalse(
            preferences.userDefaults.bool(forKey: PlainsongPreferences.Keys.animatesThemeBackground)
        )
    }

    func testIncreaseContrastLeavesTheStoredPreviewAppearance() {
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false)
        defer { MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false) }
        let preferences = makePreferences()
        preferences.setPreviewTheme(.light)
        preferences.setEditorTheme(.asciiGlass)
        XCTAssertTrue(preferences.showsASCIIGlassBackdrop)

        preferences.applyAccessibilityIncreaseContrast(true)
        XCTAssertTrue(preferences.editorIncreaseContrast)
        XCTAssertFalse(preferences.showsASCIIGlassBackdrop)
        XCTAssertEqual(preferences.previewDocumentTheme, "light")
        XCTAssertEqual(preferences.editorTheme, .asciiGlass)
        XCTAssertEqual(
            preferences.resolvedEditorSyntaxTheme.backgroundColor.alphaComponent,
            1,
            accuracy: 0.01
        )
    }

    func testMotionPausesForReduceMotionLowPowerAndOcclusion() {
        let running = ASCIIGlassMotion(
            userWantsAnimation: true,
            reduceMotion: false,
            lowPowerMode: false,
            windowOccluded: false
        )
        XCTAssertTrue(running.animates)
        XCTAssertFalse(ASCIIGlassMotion(
            userWantsAnimation: false,
            reduceMotion: false,
            lowPowerMode: false,
            windowOccluded: false
        ).animates)
        XCTAssertFalse(ASCIIGlassMotion(
            userWantsAnimation: true,
            reduceMotion: true,
            lowPowerMode: false,
            windowOccluded: false
        ).animates)
        XCTAssertFalse(ASCIIGlassMotion(
            userWantsAnimation: true,
            reduceMotion: false,
            lowPowerMode: true,
            windowOccluded: false
        ).animates)
        XCTAssertFalse(ASCIIGlassMotion(
            userWantsAnimation: true,
            reduceMotion: false,
            lowPowerMode: false,
            windowOccluded: true
        ).animates)
    }

    func testWindowChromeRestoresTheRememberedFlags() {
        let original = ASCIIGlassWindowChrome(
            isOpaque: true,
            titlebarAppearsTransparent: false,
            hidesTitlebarSeparator: false
        )
        let enabled = ASCIIGlassWindowChrome.transition(
            current: original,
            remembered: nil,
            showsGlass: true
        )
        XCTAssertEqual(enabled.chrome, .glass)
        XCTAssertEqual(enabled.remembered, original)

        let repeated = ASCIIGlassWindowChrome.transition(
            current: enabled.chrome,
            remembered: enabled.remembered,
            showsGlass: true
        )
        XCTAssertEqual(repeated.remembered, original)

        let restored = ASCIIGlassWindowChrome.transition(
            current: repeated.chrome,
            remembered: repeated.remembered,
            showsGlass: false
        )
        XCTAssertEqual(restored.chrome, original)
        XCTAssertNil(restored.remembered)
    }

    private func makePreferences() -> PlainsongPreferences {
        let suiteName = "PlainsongASCIIGlass.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-ascii-glass-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return PlainsongPreferences(
            userDefaults: defaults,
            editorThemeLibrary: EditorThemeLibrary(directory: directory)
        )
    }
}
