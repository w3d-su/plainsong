import AppKit
@testable import EditorKit
import MarkdownCore
import XCTest

/// Insert Inline/Display Math wraps the native edit in its own undo group. When App
/// refuses the publication and the source is restored, no part of it may stay behind.
@MainActor
final class EditingBehaviorsSupportMathRefusalTests: XCTestCase {
    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testRefusedMathCommandKeepsHistoryAndSelection() throws {
        for command in [MarkdownFormattingCommand.insertInlineMath, .insertDisplayMath] {
            let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one two\n\n")
            let view = fixture.textView
            let history = try XCTUnwrap(view.undoManager)
            view.insertText("O", replacementRange: NSRange(location: 0, length: 1))
            view.insertText("T", replacementRange: NSRange(location: 4, length: 1))
            history.undo()
            let selection = command == .insertInlineMath
                ? NSRange(location: 4, length: 3) : NSRange(location: 8, length: 0)
            view.textSelection = selection

            fixture.model.rejectsPublications = true
            fixture.coordinator.performCommand(.format(command), in: view)
            fixture.model.rejectsPublications = false

            XCTAssertEqual(view.text, "One two\n\n", "\(command)")
            XCTAssertEqual(view.selectedRange(), selection, "\(command)")
            XCTAssertEqual(history.groupingLevel, 0, "\(command)")
            XCTAssertTrue(history.isUndoRegistrationEnabled, "\(command)")
            history.redo()
            XCTAssertEqual(fixture.model.source, "One Two\n\n", "\(command)")
            for expected in ["One two\n\n", "one two\n\n"] {
                history.undo()
                XCTAssertEqual(fixture.model.source, expected, "\(command)")
            }
            XCTAssertFalse(history.canUndo, "\(command)")
        }
    }

    func testAcceptedMathCommandStaysOneUndoStepThroughTheCoordinator() throws {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one two")
        let history = try XCTUnwrap(fixture.textView.undoManager)
        fixture.textView.textSelection = NSRange(location: 4, length: 3)
        fixture.coordinator.performCommand(.format(.insertInlineMath), in: fixture.textView)
        XCTAssertEqual(fixture.model.source, "one $two$")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 5, length: 3))
        history.undo()
        XCTAssertEqual(fixture.model.source, "one two")
        XCTAssertFalse(history.canUndo)
        history.redo()
        XCTAssertEqual(fixture.model.source, "one $two$")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 5, length: 3))
    }
}
