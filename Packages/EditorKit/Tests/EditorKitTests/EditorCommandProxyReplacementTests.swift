@testable import EditorKit
import Foundation
import STTextView
import SwiftUI
import XCTest

/// A preview checkbox click reaches the editor through `EditorCommandProxy.replace` as a
/// native edit, instead of a whole-source assignment that reset the editor's layout.
@MainActor
final class EditorCommandProxyReplacementTests: XCTestCase {
    private let source = "- [ ] one\n- [ ] two"
    /// The state character of the second task.
    private let secondState = NSRange(location: 13, length: 1)

    func testReplacementIsAnUndoableEditWithTheCaretAfterIt() throws {
        let editor = makeEditor(selection: NSRange(location: 0, length: 0))
        let undoManager = try XCTUnwrap(editor.textView.undoManager)

        XCTAssertTrue(editor.proxy.replace(secondState, with: "x", expecting: " "))

        XCTAssertEqual(Self.text(in: editor.textView), "- [ ] one\n- [x] two")
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 14, length: 0))
        XCTAssertTrue(undoManager.canUndo)
        undoManager.undo()
        XCTAssertEqual(Self.text(in: editor.textView), source)
    }

    func testReplacementRefusesTextTheEditorNoLongerHolds() throws {
        let editor = makeEditor(selection: NSRange(location: 2, length: 0))
        let undoManager = try XCTUnwrap(editor.textView.undoManager)

        XCTAssertFalse(editor.proxy.replace(secondState, with: " ", expecting: "x"))
        XCTAssertFalse(editor.proxy.replace(NSRange(location: 30, length: 1), with: "x", expecting: " "))

        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 2, length: 0))
        XCTAssertFalse(undoManager.canUndo)
    }

    func testDetachedProxyRefusesSoTheCallerFallsBack() {
        let editor = makeEditor(selection: NSRange(location: 0, length: 0))
        editor.coordinator.detachCommandProxy(from: editor.textView)

        XCTAssertFalse(editor.proxy.replace(secondState, with: "x", expecting: " "))
        XCTAssertEqual(Self.text(in: editor.textView), source)
    }

    private struct Editor {
        let textView: STTextView
        let proxy: EditorCommandProxy
        let coordinator: MarkdownTextViewCoordinator
    }

    private func makeEditor(selection: NSRange) -> Editor {
        let textView = STTextView(frame: .zero)
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(source),
            selection: .constant(selection)
        )
        textView.textDelegate = coordinator
        textView.text = source
        textView.textSelection = selection
        textView.undoManager?.removeAllActions()
        let proxy = EditorCommandProxy()
        coordinator.attachCommandProxy(proxy, to: textView)
        return Editor(textView: textView, proxy: proxy, coordinator: coordinator)
    }

    private static func text(in textView: STTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }
}
