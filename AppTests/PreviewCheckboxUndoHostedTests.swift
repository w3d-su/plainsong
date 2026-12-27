import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
@testable import PreviewKit
import WebKit
import XCTest

/// A click in the rendered preview is a native editor step, and the preview routes Undo
/// and Redo to it. The user never has to move focus to the editor.
@MainActor
extension EditorFindHostedGateTests {
    func testPreviewUndoesAndRedoesItsOwnCheckboxClickWithoutMovingFocus() async throws {
        let source = "- [ ] one\n- [ ] two"
        let checked = "- [ ] one\n- [x] two"
        let workspace = try await mountPreviewUndoWorkspace(source: source)
        let window = workspace.window
        let session = workspace.app.shownSession
        let webView = try await waitForView(WKWebView.self, in: window)
        try await waitUntil("both tasks render") {
            try await webView.evaluateJavaScriptReply(
                "document.querySelectorAll('input[data-task-checkbox]').length"
            ) as? Int == 2
        }

        let host = try await focusPreview(in: window)
        let focus = try XCTUnwrap(window.firstResponder)
        let editor = try XCTUnwrap(editorTextView(in: window))
        func target(_ action: Selector) -> NSResponder? {
            host.supplementalTarget(forAction: action, sender: nil) as? NSResponder
        }
        let undo = Selector(("undo:"))
        let redo = Selector(("redo:"))
        XCTAssertNil(target(undo))
        _ = try await webView.evaluateJavaScriptReply(
            "document.querySelectorAll('input[data-task-checkbox]')[1].click()"
        )
        try await waitUntil("the click reaches the source") { session.text == checked }
        XCTAssertEqual(editor.text, checked)

        for (action, expected) in [(undo, source), (redo, checked), (undo, source)] {
            XCTAssertTrue(window.firstResponder === focus)
            let editorTarget = try XCTUnwrap(target(action))
            XCTAssertTrue(editorTarget === editor)
            XCTAssertTrue(NSApp.sendAction(action, to: editorTarget, from: nil))
            XCTAssertEqual(session.text, expected)
            XCTAssertEqual(editor.text, expected)
        }
        XCTAssertFalse(editor.undoManager?.canUndo == true)
        XCTAssertTrue(window.firstResponder === focus)
    }
}
