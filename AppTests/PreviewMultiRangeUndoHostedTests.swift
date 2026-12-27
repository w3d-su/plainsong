import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
import PreviewKit
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    func testFocusedPreviewReplaysMultiCaretEditWithoutMovingFocus() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "abcd")
        let window = workspace.window
        let host = try await focusPreview(in: window)
        let focus = try XCTUnwrap(window.firstResponder)
        let editor = try XCTUnwrap(editorTextView(in: window))
        let session = workspace.app.shownSession
        editor.textLayoutManager.textSelections = try [1, 3].map { offset in
            let range = NSRange(location: offset, length: 0)
            let textRange = try XCTUnwrap(NSTextRange(range, in: editor.textContentManager))
            return NSTextSelection(range: textRange, affinity: .downstream, granularity: .character)
        }
        editor.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(session.text, "aXbcXd")
        for (name, expected) in [("undo:", "abcd"), ("redo:", "aXbcXd"), ("undo:", "abcd")] {
            let action = Selector(name)
            let revision = session.version
            let target = try XCTUnwrap(host.supplementalTarget(forAction: action, sender: nil) as? NSResponder)
            XCTAssertTrue(target === editor)
            XCTAssertTrue(target.tryToPerform(action, with: nil))
            XCTAssertEqual(session.text, expected)
            XCTAssertEqual(session.version, revision + 1)
            XCTAssertEqual(editor.text, expected)
            XCTAssertTrue(window.firstResponder === focus)
        }
    }
}
