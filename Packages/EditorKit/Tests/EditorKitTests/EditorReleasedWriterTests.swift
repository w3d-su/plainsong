import AppKit
@testable import EditorKit
import XCTest

/// Rename, Move and an identical Reload release the writer and leave the text alone.
/// The next edit must take the writer back, whichever AppKit route it arrives by.
@MainActor
final class EditorReleasedWriterTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testUndoAndRedoKeepEveryEarlierStep() throws {
        let fixture = try makeReleasedFixture()
        let history = try XCTUnwrap(fixture.textView.undoManager)

        history.undo()
        XCTAssertEqual(fixture.model.source, "One two")
        XCTAssertEqual(fixture.textView.text, "One two")
        release(fixture)
        history.undo()
        XCTAssertEqual(fixture.model.source, "one two")
        XCTAssertFalse(history.canUndo)

        release(fixture)
        history.redo()
        XCTAssertEqual(fixture.model.source, "One two")
        release(fixture)
        history.redo()
        XCTAssertEqual(fixture.model.source, "One Two")
        XCTAssertFalse(history.canRedo)
    }

    func testPasteIsAcceptedAsOneUndoStep() throws {
        let fixture = try makeReleasedFixture()
        let history = try XCTUnwrap(fixture.textView.undoManager)
        fixture.textView.textSelection = NSRange(location: 7, length: 0)

        XCTAssertTrue(try paste(" 🧪三", into: fixture))
        XCTAssertEqual(fixture.model.source, "One Two 🧪三")
        history.undo()
        XCTAssertEqual(fixture.model.source, "One Two")
        history.undo()
        history.undo()
        XCTAssertEqual(fixture.model.source, "one two")
    }

    func testWordCaseCommandIsAccepted() throws {
        let fixture = try makeReleasedFixture()
        fixture.textView.textSelection = NSRange(location: 0, length: 3)

        fixture.textView.uppercaseWord(nil)
        XCTAssertEqual(fixture.model.source, "ONE Two")
        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, "One Two")
        XCTAssertTrue(fixture.textView.undoManager?.canUndo == true)
    }

    func testCompositionCommitIsAccepted() throws {
        let fixture = try makeReleasedFixture()
        let view = fixture.textView
        view.textSelection = NSRange(location: 7, length: 0)
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        view.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
        XCTAssertEqual(fixture.model.source, "One Two")
        view.insertText("注", replacementRange: .notFound)

        XCTAssertEqual(fixture.model.source, "One Two注")
        view.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, "One Two")
        XCTAssertTrue(view.undoManager?.canUndo == true)
    }

    func testUndoAfterACancelledCompositionKeepsEveryEarlierStep() throws {
        let fixture = try makeReleasedFixture()
        let view = fixture.textView
        let history = try XCTUnwrap(view.undoManager)
        view.textSelection = NSRange(location: 7, length: 0)
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        view.unmarkText()
        XCTAssertEqual(view.text, "One Two")

        history.undo()
        XCTAssertEqual(fixture.model.source, "One two")
        history.undo()
        XCTAssertEqual(fixture.model.source, "one two")
        XCTAssertFalse(history.canUndo)
    }

    func testRefusedPasteRestoresEveryCaretAndKeepsHistory() throws {
        let fixture = try makeReleasedFixture()
        let view = fixture.textView
        let history = try XCTUnwrap(view.undoManager)
        for refusesActivation in [true, false] {
            fixture.model.rejectsWriterActivations = refusesActivation
            fixture.model.rejectsPublications = !refusesActivation
            for carets in [[0], [0, 3, 7]] {
                try setCarets(carets, in: view)
                _ = try paste("X", into: fixture)
                XCTAssertEqual(view.text, "One Two")
                XCTAssertEqual(fixture.model.source, "One Two")
                XCTAssertTrue(history.isUndoRegistrationEnabled)
            }
        }
        fixture.model.rejectsPublications = false

        history.undo()
        XCTAssertEqual(fixture.model.source, "One two")
        history.undo()
        XCTAssertEqual(fixture.model.source, "one two")
        XCTAssertFalse(history.canUndo)
    }

    func testTypingAsksForTheWriterOnce() throws {
        let fixture = try makeReleasedFixture()
        let activations = fixture.model.writerActivations
        fixture.textView.insertText("!", replacementRange: NSRange(location: 7, length: 0))
        XCTAssertEqual(fixture.model.source, "One Two!")
        XCTAssertEqual(fixture.model.writerActivations, activations + 1)
    }

    /// Synchronizing a stale view installs the whole source, which cannot happen
    /// while STTextView is already replacing a range.
    func testDirectEditDoesNotSynchronizeAStaleViewInsideTheEdit() throws {
        let fixture = try makeReleasedFixture()
        fixture.model.source = "peer 🖋 One Two"
        fixture.model.revision += 1
        let activations = fixture.model.writerActivations
        fixture.textView.textSelection = NSRange(location: 0, length: 3)
        fixture.textView.uppercaseWord(nil)

        XCTAssertEqual(fixture.model.writerActivations, activations)
        XCTAssertEqual(fixture.textView.text, "peer 🖋 One Two")
        XCTAssertEqual(fixture.model.source, "peer 🖋 One Two")
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    /// App's source can move on before SwiftUI updates the view. The carets belong to
    /// the old source, so no part of the command may land in the new one.
    func testStaleViewRefusesPasteAndYankAtEveryCaret() throws {
        for current in ["peer 🖋 One Two", "ab"] {
            for command in Command.allCases {
                let fixture = try makeReleasedFixture()
                try prepare(command, in: fixture)
                try setCarets([0, 3, 7], in: fixture.textView)
                fixture.model.source = current
                fixture.model.revision += 1
                try run(command, in: fixture)

                XCTAssertEqual(fixture.model.source, current, "\(command)")
                XCTAssertEqual(fixture.textView.text, current, "\(command)")
                XCTAssertFalse(fixture.textView.undoManager?.canUndo == true, "\(command)")
            }
        }
    }

    /// Rename advances the revision and leaves the text alone, so every caret still fits.
    func testPasteAndYankReachEveryCaretWhenOnlyTheRevisionMovedOn() throws {
        for command in Command.allCases {
            let fixture = try makeReleasedFixture()
            let history = try XCTUnwrap(fixture.textView.undoManager)
            try prepare(command, in: fixture)
            try setCarets([0, 3, 7], in: fixture.textView)
            fixture.model.revision += 1
            try run(command, in: fixture)

            XCTAssertEqual(fixture.model.source, "XOneX TwoX", "\(command)")
            XCTAssertEqual(fixture.textView.text, "XOneX TwoX", "\(command)")
            while history.canUndo {
                history.undo()
            }
            XCTAssertEqual(fixture.model.source, "one two", "\(command)")
        }
    }

    func testRefusedDeletionDoesNotSuppressTheNextEditInTheSameKeyEvent() throws {
        for followsWithInsertion in [true, false] {
            let fixture = try makeReleasedFixture()
            let view = fixture.textView
            let history = try XCTUnwrap(view.undoManager)
            view.textSelection = NSRange(location: 3, length: 0)
            view.inputUndo.perform {
                fixture.model.rejectsPublications = true
                view.deleteBackward(nil)
                fixture.model.rejectsPublications = false
                view.textSelection = NSRange(location: followsWithInsertion ? 0 : 3, length: 0)
                if followsWithInsertion {
                    view.insertText("ZZ", replacementRange: .notFound)
                } else {
                    view.deleteBackward(nil)
                }
            }
            XCTAssertEqual(fixture.model.source, followsWithInsertion ? "ZZOne Two" : "On Two")
            for expected in ["One Two", "One two", "one two"] {
                history.undo()
                XCTAssertEqual(fixture.model.source, expected)
            }
            XCTAssertFalse(history.canUndo)
        }
    }

    private enum Command: CaseIterable {
        case paste, yank
    }

    /// Yank inserts the last killed text, so kill an "X" and leave the source as it was.
    private func prepare(_ command: Command, in fixture: Fixture) throws {
        guard command == .yank else { return }
        let view = fixture.textView
        view.insertText("X", replacementRange: NSRange(location: 7, length: 0))
        view.textSelection = NSRange(location: 7, length: 0)
        view.deleteToEndOfLine(nil)
        XCTAssertEqual(fixture.model.source, "One Two")
        release(fixture)
    }

    private func run(_ command: Command, in fixture: Fixture) throws {
        switch command {
        case .paste: _ = try paste("X", into: fixture)
        case .yank: fixture.textView.yank(nil)
        }
    }

    private func setCarets(_ offsets: [Int], in view: MarkdownSTTextView) throws {
        view.textLayoutManager.textSelections = try offsets.map { offset in
            let range = NSRange(location: offset, length: 0)
            let textRange = try XCTUnwrap(NSTextRange(range, in: view.textContentManager))
            return NSTextSelection(range: textRange, affinity: .downstream, granularity: .character)
        }
    }

    private func makeReleasedFixture() throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one two")
        fixture.model.requiresActiveWriter = true
        fixture.textView.insertText("O", replacementRange: NSRange(location: 0, length: 1))
        fixture.textView.insertText("T", replacementRange: NSRange(location: 4, length: 1))
        XCTAssertEqual(fixture.model.source, "One Two")
        release(fixture)
        return fixture
    }

    private func release(_ fixture: Fixture) {
        XCTAssertNotNil(fixture.model.activeWriterInstallation)
        fixture.model.activeWriterInstallation = nil
    }

    private func paste(_ string: String, into fixture: Fixture) throws -> Bool {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(string, forType: .string))
        return fixture.textView.readSelection(from: pasteboard, type: .string)
    }
}
