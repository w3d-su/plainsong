import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
import WebKit
import XCTest

/// Format ▸ Line Breaks in the hosted app (project-reference.md §6.3, §6.4): the submenu,
/// delivery to the focused editor only, the confirmation sheet, one Undo step and focus
/// back in the editor, in each layout mode.
@MainActor
extension EditorFindHostedGateTests {
    func testFormatLineBreaksMenuListsTheConversionsWithoutShortcuts() async throws {
        let conversions = LineBreakConversionOperation.allCases.map(\.menuTitle)
        XCTAssertEqual(conversions, [
            "Convert Soft Breaks to Hard Breaks…",
            "Convert Hard Breaks to Soft Breaks…",
            "Convert Soft Breaks to Paragraphs…",
        ])
        // The hosted app builds its real SwiftUI command menu on the main run loop.
        for _ in 0 ..< 100 {
            if lineBreaksMenu()?.items.contains(where: { $0.title == conversions[2] }) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let menu = try XCTUnwrap(lineBreaksMenu())
        let titles = menu.items.map(\.title)
        let first = try XCTUnwrap(titles.firstIndex(of: conversions[0]), "\(titles)")
        XCTAssertEqual(Array(titles[first...].prefix(3)), conversions, "the three conversions, in order")
        let preserve = try XCTUnwrap(titles.firstIndex(of: "Preserve Single Line Breaks"))
        XCTAssertLessThan(preserve, first)
        XCTAssertGreaterThan(first, 0)
        XCTAssertTrue(menu.items.prefix(first).last?.isSeparatorItem == true, "a separator follows the display setting")
        for title in conversions {
            XCTAssertEqual(titles.filter { $0 == title }.count, 1, "\(title) appears once")
            let item = try XCTUnwrap(menu.items.first { $0.title == title })
            XCTAssertEqual(item.keyEquivalent, "", "\(title) has no shortcut")
        }
    }

    func testHostedLineBreakConversionInSourceOnlyLayout() async throws {
        try await assertHostedLineBreakConversion(layoutMode: .sourceOnly)
    }

    func testHostedLineBreakConversionInSourceAndPreviewLayout() async throws {
        try await assertHostedLineBreakConversion(layoutMode: .sourcePreview)
    }

    func testHostedLineBreakConversionInWYSIWYGLayout() async throws {
        try await assertHostedLineBreakConversion(layoutMode: .wysiwyg)
    }

    func testHostedLineBreakConversionPreservesMDXImportsAndExpressions() async throws {
        let prefix = "import A from './a'\nimport B from './b'\n\n<Component value={1 +\n2} />\n\n"
        try await assertHostedLineBreakConversion(layoutMode: .sourceOnly, filename: "post.mdx", prefix: prefix)
    }

    func testHostedLineBreakConversionIgnoresSidebarAndPreviewFocus() async throws {
        let source = "one\ntwo"
        let hosted = try await makeHostedEditorWorkspace(source: source, layoutMode: .sourcePreview)
        designateReplaceKeyWindow(in: hosted.group)
        let window = hosted.window
        let sidebar = try await waitForView(NSOutlineView.self, in: window)
        let preview = try await waitForView(WKWebView.self, in: window)
        for view in [sidebar, preview] as [NSView] {
            XCTAssertTrue(window.makeFirstResponder(view))
            let focused = try XCTUnwrap(window.firstResponder as? NSView)
            XCTAssertTrue(focused === view || focused.isDescendant(of: view))
            XCTAssertFalse(EditorCommandDispatcher.performLineBreakConversion(.softToHard))
            XCTAssertNil(window.attachedSheet)
            XCTAssertEqual(hosted.appState.shownSession.text, source)
        }
    }

    func testHostedLineBreakConversionRefusesAnExternalReloadDuringConfirmation() async throws {
        let hosted = try await makeHostedEditorWorkspace(source: "one\ntwo")
        designateReplaceKeyWindow(in: hosted.group)
        let editor = try hostedEditor(hosted)
        let app = hosted.appState
        XCTAssertTrue(EditorCommandDispatcher.performLineBreakConversion(.softToHard))
        try await waitUntil("confirmation opens") { hosted.window.attachedSheet != nil }
        let sheet = try XCTUnwrap(hosted.window.attachedSheet)
        let convert = try XCTUnwrap(Self.lineBreakSheetButton("Convert", in: sheet.contentView))
        let disk = "reloaded\ntext"
        try disk.write(to: hosted.postURL, atomically: true, encoding: .utf8)
        app.refreshWorkspaceAfterFileSystemChange()
        try await waitUntil("external reload reaches the editor behind the sheet") {
            app.shownSession.text == disk && MarkdownTextView.textStorage(of: editor)?.string == disk
        }
        XCTAssertTrue(hosted.window.attachedSheet === sheet)
        convert.performClick(nil)
        try await waitUntil("confirmation closes") { hosted.window.attachedSheet == nil }
        XCTAssertEqual(app.shownSession.text, disk)
        XCTAssertEqual(MarkdownTextView.textStorage(of: editor)?.string, disk)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
    }

    private func assertHostedLineBreakConversion(
        layoutMode: EditorLayoutMode,
        filename: String = "post.md",
        prefix: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let suffix = layoutMode == .wysiwyg ? "\n\n**bold** ![alt](fixture.png)" : ""
        let source = prefix + "**one**\ntwo\n\n- item\n  next" + suffix
        let expected = prefix + "**one**\\\ntwo\n\n- item\\\n  next" + suffix
        let hosted = try await makeHostedEditorWorkspace(
            source: source,
            filename: filename,
            assets: layoutMode == .wysiwyg ? ["fixture.png": reconciledFixturePNG()] : [:],
            layoutMode: layoutMode
        )
        designateReplaceKeyWindow(in: hosted.group)
        let app = hosted.appState
        let window = hosted.window
        let editor = try hostedEditor(hosted)
        XCTAssertTrue(app.hasOpenDocument, file: file, line: line)
        XCTAssertTrue(MenuBarSnapshot(appState: app).hasOpenDocument, "the submenu is enabled", file: file, line: line)

        XCTAssertTrue(window.makeFirstResponder(editor), file: file, line: line)
        editor.textSelection = NSRange(location: 0, length: 0)
        if layoutMode == .wysiwyg { try await waitForLineBreakPresentation(hosted) }
        XCTAssertTrue(EditorCommandDispatcher.performLineBreakConversion(.softToHard), file: file, line: line)
        try await waitUntil("the confirmation sheet opens on the workspace window") {
            window.attachedSheet != nil
        }
        let sheet = try XCTUnwrap(window.attachedSheet, file: file, line: line)
        let labels = Self.lineBreakSheetStrings(in: sheet.contentView)
        XCTAssertTrue(
            labels.contains("Convert 2 soft line breaks to hard line breaks?"),
            "\(labels)",
            file: file,
            line: line
        )
        let convert = try XCTUnwrap(Self.lineBreakSheetButton("Convert", in: sheet.contentView), file: file, line: line)
        convert.performClick(nil)
        try await waitUntil("Convert writes the conversion and closes the sheet") {
            app.shownSession.text == expected && window.attachedSheet == nil
        }
        XCTAssertTrue(window.firstResponder === editor, "focus returns to the editor", file: file, line: line)
        XCTAssertEqual(
            MarkdownTextView.textStorage(of: editor)?.string,
            expected,
            "no projected text enters the source",
            file: file,
            line: line
        )

        if layoutMode == .wysiwyg { try await waitForLineBreakPresentation(hosted) }
        editor.undoManager?.undo()
        try await waitUntil("one Undo restores the document") { app.shownSession.text == source }
        if layoutMode == .wysiwyg { try await waitForLineBreakPresentation(hosted) }
        XCTAssertFalse(editor.undoManager?.canUndo == true, "the conversion was one Undo step", file: file, line: line)
    }

    private func waitForLineBreakPresentation(_ hosted: HostedReplaceWorkspace) async throws {
        let editor = try hostedEditor(hosted)
        try await waitUntil("folds and thumbnail match the current source") {
            editor.replacePresentationSnapshot?.sourceRevision == hosted.appState.shownSession.version
                && self.hasFoldsAndReadyImage(self.reconciledPresentation(editor))
        }
    }

    private func lineBreaksMenu() -> NSMenu? {
        NSApp.mainMenu?.items.first { $0.title == "Format" }?.submenu?
            .items.first { $0.title == "Line Breaks" }?.submenu
    }

    private static func lineBreakSheetButton(_ title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title {
            return button
        }
        return view.subviews.lazy.compactMap { lineBreakSheetButton(title, in: $0) }.first
    }

    private static func lineBreakSheetStrings(in view: NSView?) -> [String] {
        guard let view else { return [] }
        var strings: [String] = []
        if let field = view as? NSTextField {
            strings.append(field.stringValue)
        }
        for subview in view.subviews {
            strings += lineBreakSheetStrings(in: subview)
        }
        return strings
    }
}
