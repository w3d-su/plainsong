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
        fixture.model.rejectsWriterActivations = true
        for ranges in [[NSRange(location: 0, length: 0)], [0, 3, 7].map { NSRange(location: $0, length: 0) }] {
            view.textLayoutManager.textSelections = try ranges.map { range in
                let textRange = try XCTUnwrap(NSTextRange(range, in: view.textContentManager))
                return NSTextSelection(range: textRange, affinity: .downstream, granularity: .character)
            }
            _ = try paste("X", into: fixture)
            XCTAssertEqual(view.text, "One Two")
            XCTAssertEqual(fixture.model.source, "One Two")
            XCTAssertTrue(history.isUndoRegistrationEnabled)
        }
        fixture.model.rejectsWriterActivations = false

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
        _ = try paste("X", into: fixture)

        XCTAssertEqual(fixture.model.writerActivations, activations)
        XCTAssertEqual(fixture.textView.text, "peer 🖋 One Two")
        XCTAssertEqual(fixture.model.source, "peer 🖋 One Two")
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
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
