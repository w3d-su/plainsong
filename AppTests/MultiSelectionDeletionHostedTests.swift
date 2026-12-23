import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

/// Edit ▸ Delete over several selected ranges in the hosted app (project-reference.md §6.3).
/// Cut is the same command after a copy; the package tests run it with a private pasteboard.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedDeleteRemovesEverySelectedRangeInSourceOnlyLayout() async throws {
        try await assertHostedMultiSelectionDeletion(layoutMode: .sourceOnly)
    }

    func testHostedDeleteRemovesEverySelectedRangeInWYSIWYGLayout() async throws {
        try await assertHostedMultiSelectionDeletion(layoutMode: .wysiwyg)
    }

    /// App already holds a newer source that SwiftUI has not delivered to the editor.
    func testHostedDeleteRefusesEveryRangeWhenTheEditorIsBehindApp() async throws {
        let source = "one two three four"
        let newer = "zero " + source
        let hosted = try await makeHostedEditorWorkspace(source: source)
        let editor = try hostedEditor(hosted)
        editor.selectRanges(ranges(of: ["one", "three"], in: source))
        hosted.appState.replaceDocumentText(newer)
        XCTAssertEqual(MarkdownTextView.textStorage(of: editor)?.string, source, "the editor is still behind")
        let version = hosted.appState.shownSession.version

        XCTAssertTrue(hosted.window.firstResponder?.tryToPerform(#selector(NSText.delete(_:)), with: nil) == true)

        XCTAssertEqual(hosted.appState.shownSession.text, newer)
        XCTAssertEqual(hosted.appState.shownSession.version, version)
        XCTAssertEqual(MarkdownTextView.textStorage(of: editor)?.string, newer)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
    }

    private func assertHostedMultiSelectionDeletion(layoutMode: EditorLayoutMode) async throws {
        let source = "**one** 二 `three` four"
        let expected = " 二  four"
        let hosted = try await makeHostedEditorWorkspace(source: source, layoutMode: layoutMode)
        let app = hosted.appState
        let editor = try hostedEditor(hosted)
        let undoManager = try XCTUnwrap(editor.undoManager)
        let coordinator = try XCTUnwrap(editor.textDelegate as? MarkdownTextViewCoordinator)
        let version = app.shownSession.version
        editor.selectRanges(ranges(of: ["**one**", "`three`"], in: source))
        let beforeDeletion = coordinator.lastAppliedHighlightRevision

        XCTAssertTrue(hosted.window.firstResponder?.tryToPerform(#selector(NSText.delete(_:)), with: nil) == true)

        XCTAssertEqual(app.shownSession.text, expected)
        XCTAssertEqual(app.shownSession.version, version + 1, "one publication")
        XCTAssertTrue(app.shownSession.isDirty)
        try await waitForStyling(of: editor, in: app, after: beforeDeletion)
        XCTAssertEqual(MarkdownTextView.textStorage(of: editor)?.string, expected)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))

        let beforeUndo = coordinator.lastAppliedHighlightRevision
        undoManager.undo()
        XCTAssertEqual(app.shownSession.text, source, "one Undo restores every range")
        XCTAssertFalse(app.shownSession.isDirty)
        XCTAssertFalse(undoManager.canUndo)
        try await waitForStyling(of: editor, in: app, after: beforeUndo)
        XCTAssertEqual(MarkdownTextView.textStorage(of: editor)?.string, source)

        undoManager.redo()
        XCTAssertEqual(app.shownSession.text, expected)
        XCTAssertFalse(undoManager.canRedo)
    }

    private func ranges(of strings: [String], in source: String) -> [NSRange] {
        strings.map { (source as NSString).range(of: $0) }
    }

    private func waitForStyling(of editor: MarkdownSTTextView, in app: AppState, after revision: Int?) async throws {
        let coordinator = try XCTUnwrap(editor.textDelegate as? MarkdownTextViewCoordinator)
        try await waitUntil("the highlight pass reaches the current source") {
            coordinator.lastAppliedHighlightRevision != nil
                && coordinator.lastAppliedHighlightRevision != revision
                && coordinator.currentInstalledSourceSnapshot?.revision == app.shownSession.version
                && (editor.wysiwygZeroWidthContentStorageDelegate == nil
                    || editor.replacePresentationSnapshot?.sourceRevision == app.shownSession.version)
        }
    }
}
