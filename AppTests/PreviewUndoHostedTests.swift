import AppKit
@testable import EditorKit
@testable import Plainsong
import PreviewKit
import WebKit
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    func testPreviewRoutesNativeTaskUndoAndRedoWithoutMovingFocus() async throws {
        let source = "- [ ] task\n"
        let fixture = try makeWorkspaceFixture(files: ["post.md": source])
        let app = fixture.appState
        app.setLayoutMode(.sourcePreview)
        app.openExternalFile(fixture.root)
        try await waitUntil("source opens") { app.shownSession.text == source }
        let group = makeHostedWorkspaceGroup(fixture: fixture)
        let window = mountDesignatedKeyWorkspace(in: group, appState: app)
        designateKeyWindow(window, in: group)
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
