import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

/// A glass editor theme mounts its backdrop behind a transparent editor in the workspace
/// window, follows the accessibility settings, changes glass in place, and leaves with the theme.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedGlassBackdropFollowsTheThemeAndAccessibility() async throws {
        let hosted = try await makeHostedEditorWorkspace(source: "# Glass\n\nFrosted glass over the desktop.\n")
        let preferences = hosted.appState.preferences
        addTeardownBlock { @MainActor in restoreIncreaseContrast() }
        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        let editor = try hostedEditor(hosted)
        XCTAssertNil(glassBackdrop(in: hosted.window))

        preferences.setEditorTheme(.glacierGlass)
        try await waitUntil("the backdrop mounts and the editor clears its background") {
            self.glassBackdrop(in: hosted.window) != nil
                && editor.backgroundColor?.usingColorSpace(.sRGB)?.alphaComponent == 0
        }
        let backdrop = try XCTUnwrap(glassBackdrop(in: hosted.window))
        XCTAssertEqual(backdrop.theme, .glacier)
        XCTAssertEqual(backdrop.style, GlassBackdropView.Style())
        let scrollView = try XCTUnwrap(editor.enclosingScrollView)
        let editorFrame = scrollView.convert(scrollView.bounds, to: nil)
        XCTAssertTrue(
            backdrop.convert(backdrop.bounds, to: nil).contains(editorFrame),
            "the glass is behind the editor"
        )
        XCTAssertNil(backdrop.hitTest(backdrop.convert(NSPoint(x: editorFrame.midX, y: editorFrame.midY), from: nil)))
        XCTAssertEqual(preferences.livePreviewTheme, MarkdownEditorTheme.glacierGlass.rawValue)

        preferences.setEditorTheme(.duskGlass)
        try await waitUntil("another glass theme recolors the same backdrop") {
            self.glassBackdrop(in: hosted.window)?.theme == .dusk
        }
        XCTAssertTrue(glassBackdrop(in: hosted.window) === backdrop, "the blur is not rebuilt")
        XCTAssertEqual(preferences.livePreviewTheme, MarkdownEditorTheme.duskGlass.rawValue)

        preferences.reapplyEditorThemeForAccessibilityChange(.init(reduceMotion: true, reduceTransparency: true))
        try await waitUntil("Reduce Motion and Reduce Transparency restyle the backdrop") {
            self.glassBackdrop(in: hosted.window)?.style == .init(animates: false, isOpaque: true)
        }

        preferences.reapplyEditorThemeForAccessibilityChange(.init(increaseContrast: true))
        try await waitUntil("Increase Contrast removes the backdrop and paints the standard background") {
            self.glassBackdrop(in: hosted.window) == nil
                && editor.backgroundColor?.usingColorSpace(.sRGB)?.alphaComponent == 1
        }
        XCTAssertEqual(preferences.livePreviewTheme, preferences.previewTheme.rawValue)

        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        try await waitUntil("the backdrop returns") { self.glassBackdrop(in: hosted.window) != nil }
        preferences.setEditorTheme(.frostedGlass)
        try await waitUntil("Frosted Glass shows the blur without light") {
            guard let frosted = self.glassBackdrop(in: hosted.window) else { return false }
            return frosted.theme == .frosted && !frosted.tree.hasAnimations
        }
        preferences.setEditorTheme(.standard)
        try await waitUntil("another theme removes the backdrop and paints the editor again") {
            self.glassBackdrop(in: hosted.window) == nil
                && editor.backgroundColor?.usingColorSpace(.sRGB)?.alphaComponent == 1
        }
    }

    private func glassBackdrop(in window: NSWindow) -> GlassBackdropView? {
        var pending = [window.contentView].compactMap(\.self)
        while let view = pending.popLast() {
            if let backdrop = view as? GlassBackdropView {
                return backdrop
            }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }
}

@MainActor
final class GlassThemePreferencesTests: XCTestCase {
    private var suiteName = ""

    func testBackdropAndLivePreviewThemeFollowTheEditorTheme() throws {
        let preferences = try makePreferences()
        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        preferences.setPreviewTheme(.dark)
        XCTAssertEqual(preferences.themeBackdrop, .none)
        XCTAssertEqual(preferences.livePreviewTheme, "dark")

        for (theme, glass) in [
            (MarkdownEditorTheme.glacierGlass, GlassTheme.glacier),
            (.duskGlass, .dusk),
            (.frostedGlass, .frosted),
        ] {
            preferences.setEditorTheme(theme)
            XCTAssertEqual(preferences.themeBackdrop, .glass(glass, .init()))
            XCTAssertEqual(preferences.livePreviewTheme, theme.rawValue)
            XCTAssertEqual(preferences.previewTheme, .dark, "export keeps reading the Preview setting")
        }

        preferences.setEditorTheme(.graphite)
        XCTAssertEqual(preferences.themeBackdrop, .none)
        XCTAssertEqual(preferences.livePreviewTheme, "dark")
    }

    func testAccessibilityChangesRestyleOrRemoveTheBackdrop() throws {
        let preferences = try makePreferences()
        preferences.reapplyEditorThemeForAccessibilityChange(EditorThemeAccessibility())
        preferences.setEditorTheme(.duskGlass)
        var notifications = 0
        preferences.onChange = { notifications += 1 }

        preferences.reapplyEditorThemeForAccessibilityChange(.init(reduceMotion: true))
        XCTAssertEqual(preferences.themeBackdrop, .glass(.dusk, .init(animates: false)))
        XCTAssertEqual(notifications, 1)

        preferences.reapplyEditorThemeForAccessibilityChange(.init(reduceTransparency: true))
        XCTAssertEqual(preferences.themeBackdrop, .glass(.dusk, .init(animates: true, isOpaque: true)))

        let revision = preferences.editorThemeRevision
        preferences.reapplyEditorThemeForAccessibilityChange(.init(increaseContrast: true))
        XCTAssertEqual(preferences.themeBackdrop, .none)
        XCTAssertEqual(preferences.livePreviewTheme, preferences.previewTheme.rawValue)
        XCTAssertGreaterThan(preferences.editorThemeRevision, revision, "the editor re-reads its colors")
        XCTAssertEqual(preferences.editorTheme, .duskGlass, "the selection stays")

        let unchanged = notifications
        preferences.reapplyEditorThemeForAccessibilityChange(.init(increaseContrast: true))
        XCTAssertEqual(notifications, unchanged, "an unchanged setting publishes nothing")
    }

    func testGlassThemesSurviveARelaunch() throws {
        for theme in [MarkdownEditorTheme.glacierGlass, .duskGlass, .frostedGlass] {
            let preferences = try makePreferences()
            preferences.setEditorTheme(theme)
            let relaunched = try PlainsongPreferences(
                userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName)),
                editorThemeLibrary: preferences.editorThemeLibrary
            )
            XCTAssertEqual(relaunched.editorTheme, theme)
            XCTAssertEqual(relaunched.editorThemeIdentifier, theme.rawValue)
            XCTAssertTrue(
                relaunched.resolvedEditorSyntaxTheme.textColor === MarkdownSyntaxTheme.builtIn(theme).textColor
            )
            XCTAssertNil(relaunched.editorThemeFallbackNotice)
        }
    }

    /// A theme imported under a glass theme's id before it became built-in no longer loads;
    /// the built-in theme takes the saved selection and a notice says why the colors changed.
    func testAThemeImportedUnderTheNewBuiltInIdGetsANotice() throws {
        let preferences = try makePreferences { defaults, directory in
            defaults.set("frosted-glass", forKey: "Plainsong.settings.editorTheme")
            try Data(#"{"schemaVersion":1,"id":"frosted-glass","name":"Mine","light":{}}"#.utf8)
                .write(to: directory.appendingPathComponent("frosted-glass.json"))
        }
        XCTAssertEqual(preferences.editorTheme, .frostedGlass)
        XCTAssertFalse(preferences.importedEditorThemes.contains { $0.id == "frosted-glass" })
        XCTAssertEqual(
            preferences.editorThemeFallbackNotice,
            PlainsongPreferences.shadowedEditorThemeNotice(for: .frostedGlass)
        )

        let unaffected = try makePreferences { defaults, _ in
            defaults.set("frosted-glass", forKey: "Plainsong.settings.editorTheme")
        }
        XCTAssertNil(unaffected.editorThemeFallbackNotice)
    }

    private func makePreferences(
        setUp: (UserDefaults, URL) throws -> Void = { _, _ in }
    ) throws -> PlainsongPreferences {
        suiteName = "GlassThemePreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-glass-\(UUID().uuidString)", isDirectory: true)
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
