import AppKit
@testable import EditorKit
@testable import Plainsong
import PreviewKit
import WebKit
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    private func mountPreviewUndoWorkspace(
        source: String
    ) async throws -> (AppState, HostedWorkspaceGroup, DesignatedKeyWindow) {
        let fixture = try makeWorkspaceFixture(files: ["post.md": source])
        let app = fixture.appState
        app.setLayoutMode(.sourcePreview)
        app.openExternalFile(fixture.root)
        try await waitUntil("source opens") { app.shownSession.text == source }
        let group = makeHostedWorkspaceGroup(fixture: fixture)
        let window = mountDesignatedKeyWorkspace(in: group, appState: app)
        designateKeyWindow(window, in: group)
        return (app, group, window)
    }

    func testPreviewUndoStopsAtTheSourceReconciledDuringComposition() async throws {
        let (app, _, window) = try await mountPreviewUndoWorkspace(source: "aoldB")
        let webView = try await waitForView(WKWebView.self, in: window)
        let host = try XCTUnwrap(webView.superview as? PreviewWebHostView)
        let editor = try XCTUnwrap(editorTextView(in: window))
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertTrue(editor.undoManager?.canUndo == true)

        // Another writer replaces "old" while the local composition is pending.
        editor.textSelection = NSRange(location: 4, length: 0)
        editor.setMarkedText("ㄊ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        XCTAssertTrue(editor.hasMarkedText())
        app.replaceDocumentText("A🧪B")
        editor.insertText("臺", replacementRange: .notFound)
        let reconciled = "A🧪臺B"
        XCTAssertEqual(app.shownSession.text, reconciled)
        XCTAssertEqual(editor.text, reconciled)
        XCTAssertTrue(window.makeFirstResponder(webView))
        let focus = try XCTUnwrap(window.firstResponder)
        let undo = Selector(("undo:"))
        let item = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: item))

        editor.insertText("!", replacementRange: NSRange(location: reconciled.utf16.count, length: 0))
        XCTAssertEqual(app.shownSession.text, reconciled + "!")
        let target = try XCTUnwrap(host.supplementalTarget(forAction: undo, sender: item) as? NSResponder)
        XCTAssertTrue(target.tryToPerform(undo, with: item))
        XCTAssertEqual(app.shownSession.text, reconciled)
        XCTAssertEqual(editor.text, reconciled)
        XCTAssertFalse(editor.validateMenuItem(item))
        XCTAssertTrue(window.firstResponder === focus)
        let redo = Selector(("redo:"))
        let redoItem = NSMenuItem(title: "Redo", action: redo, keyEquivalent: "Z")
        let redoTarget = try XCTUnwrap(host.supplementalTarget(forAction: redo, sender: redoItem) as? NSResponder)
        XCTAssertTrue(redoTarget.tryToPerform(redo, with: redoItem))
        XCTAssertEqual(app.shownSession.text, reconciled + "!")
        XCTAssertEqual(editor.text, reconciled + "!")
        XCTAssertTrue(window.firstResponder === focus)
    }

    func testPreviewRoutesNativeTaskUndoAndRedoWithoutMovingFocus() async throws {
        let source = "- [ ] task\n"
        let (app, group, window) = try await mountPreviewUndoWorkspace(source: source)
        let webView = try await waitForView(WKWebView.self, in: window)
        let host = try XCTUnwrap(webView.superview as? PreviewWebHostView)
        let editor = try XCTUnwrap(editorTextView(in: window))
        let undo = Selector(("undo:"))
        let redo = Selector(("redo:"))
        let undoItem = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: redo, keyEquivalent: "Z")
        func target(_ action: Selector) -> NSResponder? {
            host.supplementalTarget(forAction: action, sender: nil) as? NSResponder
        }

        // Exercise routing independently of how the native step was registered.
        XCTAssertTrue(window.makeFirstResponder(webView))
        let focus = try XCTUnwrap(window.firstResponder)
        XCTAssertNil(target(undo))
        editor.insertText("x", replacementRange: NSRange(location: 3, length: 1))
        let checked = "- [x] task\n"
        XCTAssertEqual(app.shownSession.text, checked)
        XCTAssertTrue(window.firstResponder === focus)
        XCTAssertNil(host.supplementalTarget(forAction: Selector(("toggleBoldface:")), sender: nil))
        XCTAssertTrue(target(undo) === editor)
        XCTAssertTrue(editor.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, editor.undoManager?.undoMenuItemTitle)
        XCTAssertFalse(editor.validateMenuItem(redoItem))
        XCTAssertTrue(try XCTUnwrap(target(undo)).tryToPerform(undo, with: undoItem))
        XCTAssertEqual(app.shownSession.text, source)
        XCTAssertTrue(window.firstResponder === focus)
        XCTAssertFalse(editor.validateMenuItem(undoItem))
        XCTAssertTrue(editor.validateMenuItem(redoItem))
        XCTAssertTrue(try XCTUnwrap(target(redo)).tryToPerform(redo, with: redoItem))
        XCTAssertEqual(app.shownSession.text, checked)
        XCTAssertTrue(window.firstResponder === focus)

        designateKeyWindow(nil, in: group)
        XCTAssertNil(target(undo))
        designateKeyWindow(window, in: group)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertNil(target(undo))
        XCTAssertTrue(window.makeFirstResponder(webView))
        XCTAssertTrue(target(undo) === editor)
        XCTAssertNil(EditorSelectionProbe.previewUndoTarget(in: window, installations: []))
        editor.isEditable = false
        XCTAssertNil(target(undo))
        editor.isEditable = true
        app.replaceDocumentText("different source")
        XCTAssertNil(target(undo), "The installed source is already stale")
        try await waitUntil("whole source replacement installs") { editor.text == "different source" }
        XCTAssertNil(target(undo), "Do not expose an older native step for a non-native write")
        editor.insertText("D", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertEqual(app.shownSession.text, "Different source")
        XCTAssertTrue(try XCTUnwrap(target(undo)).tryToPerform(undo, with: undoItem))
        XCTAssertEqual(app.shownSession.text, "different source")
        XCTAssertFalse(editor.validateMenuItem(undoItem), "A second undo must not reach the old source")
    }
}
