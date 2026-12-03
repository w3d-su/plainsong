import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

/// The Prism Glass editor theme mounts its backdrop behind a transparent editor in the
/// workspace window, follows the accessibility settings, and leaves with the theme.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedPrismGlassBackdropFollowsTheThemeAndAccessibility() async throws {
        let hosted = try await makeHostedEditorWorkspace(source: "# Prism Glass\n\nFrosted glass over light.\n")
        let preferences = hosted.appState.preferences
        addTeardownBlock { @MainActor in restoreIncreaseContrast() }
        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        let editor = try hostedEditor(hosted)
        XCTAssertNil(prismGlassBackdrop(in: hosted.window))

        preferences.setEditorTheme(.prismGlass)
        try await waitUntil("the backdrop mounts and the editor clears its background") {
            self.prismGlassBackdrop(in: hosted.window) != nil
                && editor.backgroundColor?.usingColorSpace(.sRGB)?.alphaComponent == 0
        }
        let backdrop = try XCTUnwrap(prismGlassBackdrop(in: hosted.window))
        XCTAssertEqual(backdrop.style, PrismGlassBackdropView.Style())
        let scrollView = try XCTUnwrap(editor.enclosingScrollView)
        let editorFrame = scrollView.convert(scrollView.bounds, to: nil)
        XCTAssertTrue(
            backdrop.convert(backdrop.bounds, to: nil).contains(editorFrame),
            "the light is behind the editor"
        )
        XCTAssertNil(backdrop.hitTest(backdrop.convert(NSPoint(x: editorFrame.midX, y: editorFrame.midY), from: nil)))
        XCTAssertEqual(preferences.livePreviewTheme, MarkdownEditorTheme.prismGlass.rawValue)

        preferences.reapplyEditorThemeForAccessibilityChange(.init(reduceMotion: true, reduceTransparency: true))
        try await waitUntil("Reduce Motion and Reduce Transparency restyle the backdrop") {
            self.prismGlassBackdrop(in: hosted.window)?.style == .init(animates: false, isOpaque: true)
        }

        preferences.reapplyEditorThemeForAccessibilityChange(.init(increaseContrast: true))
        try await waitUntil("Increase Contrast removes the backdrop and paints the standard background") {
            self.prismGlassBackdrop(in: hosted.window) == nil
                && editor.backgroundColor?.usingColorSpace(.sRGB)?.alphaComponent == 1
        }
        XCTAssertEqual(preferences.livePreviewTheme, preferences.previewTheme.rawValue)

        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        try await waitUntil("the backdrop returns") { self.prismGlassBackdrop(in: hosted.window) != nil }
        preferences.setEditorTheme(.standard)
        try await waitUntil("another theme removes the backdrop and paints the editor again") {
            self.prismGlassBackdrop(in: hosted.window) == nil
                && editor.backgroundColor?.usingColorSpace(.sRGB)?.alphaComponent == 1
        }
    }

    private func prismGlassBackdrop(in window: NSWindow) -> PrismGlassBackdropView? {
        var pending = [window.contentView].compactMap(\.self)
        while let view = pending.popLast() {
            if let backdrop = view as? PrismGlassBackdropView {
                return backdrop
            }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }
}

@MainActor
final class PrismGlassPreferencesTests: XCTestCase {
    private var suiteName = ""

    func testBackdropAndLivePreviewThemeFollowTheEditorTheme() throws {
        let preferences = try makePreferences()
        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        preferences.setPreviewTheme(.dark)
        XCTAssertEqual(preferences.themeBackdrop, .none)
        XCTAssertEqual(preferences.livePreviewTheme, "dark")

        preferences.setEditorTheme(.prismGlass)
        XCTAssertEqual(preferences.themeBackdrop, .prismGlass(.init()))
        XCTAssertEqual(preferences.livePreviewTheme, "prism-glass")
        XCTAssertEqual(preferences.previewTheme, .dark, "export keeps reading the Preview setting")

        preferences.setEditorTheme(.graphite)
        XCTAssertEqual(preferences.themeBackdrop, .none)
        XCTAssertEqual(preferences.livePreviewTheme, "dark")
    }

    func testAccessibilityChangesRestyleOrRemoveTheBackdrop() throws {
        let preferences = try makePreferences()
        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        preferences.setEditorTheme(.prismGlass)
        var notifications = 0
        preferences.onChange = { notifications += 1 }

        preferences.reapplyEditorThemeForAccessibilityChange(.init(reduceMotion: true))
        XCTAssertEqual(preferences.themeBackdrop, .prismGlass(.init(animates: false)))
        XCTAssertEqual(notifications, 1)

        preferences.reapplyEditorThemeForAccessibilityChange(.init(reduceTransparency: true))
        XCTAssertEqual(preferences.themeBackdrop, .prismGlass(.init(animates: true, isOpaque: true)))

        let revision = preferences.editorThemeRevision
        preferences.reapplyEditorThemeForAccessibilityChange(.init(increaseContrast: true))
        XCTAssertEqual(preferences.themeBackdrop, .none)
        XCTAssertEqual(preferences.livePreviewTheme, preferences.previewTheme.rawValue)
        XCTAssertGreaterThan(preferences.editorThemeRevision, revision, "the editor re-reads its colors")

        let unchanged = notifications
        preferences.reapplyEditorThemeForAccessibilityChange(.init(increaseContrast: true))
        XCTAssertEqual(notifications, unchanged, "an unchanged setting publishes nothing")
    }

    func testPrismGlassSurvivesARelaunch() throws {
        let preferences = try makePreferences()
        preferences.setEditorTheme(.prismGlass)
        let relaunched = try PlainsongPreferences(
            userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName)),
            editorThemeLibrary: preferences.editorThemeLibrary
        )
        XCTAssertEqual(relaunched.editorTheme, .prismGlass)
        XCTAssertEqual(relaunched.editorThemeIdentifier, "prism-glass")
        XCTAssertTrue(relaunched.resolvedEditorSyntaxTheme.textColor === MarkdownSyntaxTheme.prismGlass.textColor)
        XCTAssertNil(relaunched.editorThemeFallbackNotice)
    }

    /// A theme imported as `prism-glass` before the id became built-in no longer loads; the
    /// built-in theme takes the saved selection and a notice says why the colors changed.
    func testAThemeImportedUnderTheNewBuiltInIdGetsANotice() throws {
        let preferences = try makePreferences { defaults, directory in
            defaults.set("prism-glass", forKey: "Plainsong.settings.editorTheme")
            try Data(#"{"schemaVersion":1,"id":"prism-glass","name":"Mine","light":{}}"#.utf8)
                .write(to: directory.appendingPathComponent("prism-glass.json"))
        }
        XCTAssertEqual(preferences.editorTheme, .prismGlass)
        XCTAssertFalse(preferences.importedEditorThemes.contains { $0.id == "prism-glass" })
        XCTAssertEqual(
            preferences.editorThemeFallbackNotice,
            PlainsongPreferences.shadowedEditorThemeNotice(for: .prismGlass)
        )

        let unaffected = try makePreferences { defaults, _ in
            defaults.set("prism-glass", forKey: "Plainsong.settings.editorTheme")
        }
        XCTAssertNil(unaffected.editorThemeFallbackNotice)
    }

    private func makePreferences(
        setUp: (UserDefaults, URL) throws -> Void = { _, _ in }
    ) throws -> PlainsongPreferences {
        suiteName = "PrismGlassPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-prism-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = suiteName
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        addTeardownBlock { @MainActor in restoreIncreaseContrast() }
        try setUp(defaults, directory)
        return PlainsongPreferences(
            userDefaults: defaults,
            editorThemeLibrary: EditorThemeLibrary(directory: directory)
        )
    }
}

/// The tests set Increase Contrast through preferences, which writes the global flag the
/// theme colors read; put back this Mac's setting for the tests that follow.
@MainActor
private func restoreIncreaseContrast() {
    MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    )
}
