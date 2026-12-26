import AppKit
@testable import EditorKit
import MarkdownCore
import XCTest

/// The undo steps of the source edits Return, Shift-Return and Backspace make in the preview
/// (`docs/preview-text-editing-design.md` §2.8, §2.10, gate PT13): each is one step, even
/// where it inserts at the end of the typing before it, and the first text of a block that
/// was in the preview only starts a step that the typing after it joins.
@MainActor
final class EditorSourceEditUndoGroupingTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testAnOwnStepAtTheEndOfARunIsAStepOfItsOwn() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, at: 5, insert: "a")
        _ = perform(fixture, at: 6, insert: "b")
        // Return after the typed text: an insertion where the run ends.
        XCTAssertEqual(perform(fixture, at: 7, insert: "\n\n", grouping: .ownStep), .applied(revision: 3))
        XCTAssertNil(fixture.coordinator.sourceEditTypingRun, "Nothing joins an own step")
        _ = perform(fixture, at: 9, insert: "c")
        _ = perform(fixture, at: 10, insert: "d")
        XCTAssertEqual(fixture.model.source, "Helloab\n\ncd\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Helloab\n\n\n", "The typing after the step is a run of its own")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Helloab\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertFalse(undoManager.canUndo)

        undoManager.redo()
        undoManager.redo()
        XCTAssertEqual(fixture.model.source, "Helloab\n\n\n")
    }

    func testAnOwnStepThatReplacesIsOneStep() throws {
        let fixture = try makeFixture("a\n\nb\n")
        // Backspace at the start of `b` joins it to `a`.
        XCTAssertEqual(
            perform(fixture, NSRange(location: 1, length: 2), expected: "\n\n", replacement: "", grouping: .ownStep),
            .applied(revision: 1)
        )
        _ = perform(fixture, at: 2, insert: "c")
        XCTAssertEqual(fixture.model.source, "abc\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "ab\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "a\n\nb\n")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testAFirstStepStartsARunThatTheTypingAfterItJoins() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, at: 5, insert: "a")
        // The first text of an empty paragraph Return left after `Helloa`.
        XCTAssertEqual(perform(fixture, at: 6, insert: "\n\nx", grouping: .startsStep), .applied(revision: 2))
        _ = perform(fixture, at: 9, insert: "y")
        XCTAssertEqual(fixture.model.source, "Helloa\n\nxy\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Helloa\n", "The block and its typing are one step")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testAFirstStepThatReplacesStartsNoRun() throws {
        let fixture = try makeFixture("1. a\n2. b\n")
        // The first text of an item Return left after `a`, with `b` numbered on.
        XCTAssertEqual(
            perform(fixture, NSRange(location: 4, length: 2), expected: "\n2", replacement: "\n2. x\n3",
                    grouping: .startsStep),
            .applied(revision: 1)
        )
        XCTAssertNil(fixture.coordinator.sourceEditTypingRun)
        _ = perform(fixture, at: 9, insert: "y")
        XCTAssertEqual(fixture.model.source, "1. a\n2. xy\n3. b\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "1. a\n2. x\n3. b\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "1. a\n2. b\n")
        XCTAssertFalse(undoManager.canUndo)
    }

    private func makeFixture(_ source: String) throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        XCTAssertTrue(fixture.window.makeFirstResponder(nil))
        return fixture
    }

    private func perform(
        _ fixture: Fixture,
        at location: Int,
        insert text: String,
        grouping: EditorSourceEditUndoGrouping = .typing
    ) -> EditorSourceEditOutcome {
        perform(fixture, NSRange(location: location, length: 0), expected: "", replacement: text, grouping: grouping)
    }

    private func perform(
        _ fixture: Fixture,
        _ range: NSRange,
        expected: String,
        replacement: String,
        grouping: EditorSourceEditUndoGrouping
    ) -> EditorSourceEditOutcome {
        fixture.coordinator.performSourceEdit(
            EditorSourceEditRequest(
                documentIdentity: fixture.coordinator.currentDocumentIdentity,
                sourceRevision: fixture.model.revision,
                range: range,
                expected: expected,
                replacement: replacement,
                undoGrouping: grouping
            ),
            authorization: .allowed(),
            in: fixture.textView
        )
    }
}
