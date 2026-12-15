import AppKit
@testable import EditorKit
import MarkdownCore
import XCTest

/// SPIKE evidence for `docs/preview-text-editing-design.md` (Spike B, the editor's side): a
/// source range written from outside the editor, as an edit made in the preview would be,
/// is a step of the editor's own undo stack. Single Replace already writes this way
/// (`EditorReplaceExecutorTests`). These cases add what typing in the preview adds: an
/// editor that is not first responder, one write per character, and UTF-16 ranges after
/// CJK and astral characters.
@MainActor
final class PreviewTextEditUndoSpikeTests: XCTestCase {
    private static let source = "# 嗨🎉 world\n\nTail\n"
    private static let headingEnd = ("# 嗨🎉 world" as NSString).length

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testConsecutiveWritesToAnEditorWithoutFocusPublishAndUndo() throws {
        let fixture = try makeUnfocusedFixture()
        for (index, character) in ["臺", "北", "!"].enumerated() {
            fixture.textView.insertText(
                character,
                replacementRange: NSRange(location: Self.headingEnd + index, length: 0)
            )
            XCTAssertEqual(fixture.model.revision, index + 1, "Each write is one publication")
        }
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 world臺北!\n\nTail\n")
        XCTAssertEqual(
            fixture.textView.selectedRange(),
            NSRange(location: 0, length: 0),
            "The editor's caret stays where it was"
        )
        XCTAssertFalse(fixture.window.firstResponder === fixture.textView, "Writing does not take focus")

        // A write with an explicit range does not join the typing group before it, so a
        // word typed in the preview would take one undo per character unless the writes
        // are grouped on purpose.
        let steps = undoAll(in: fixture)
        XCTAssertEqual(steps, 3)
        XCTAssertEqual(fixture.model.source, Self.source)
        XCTAssertFalse(fixture.model.isDirty)

        for _ in 0 ..< 3 {
            fixture.textView.undoManager?.redo()
        }
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 world臺北!\n\nTail\n")
    }

    func testWritesInsideOneUndoGroupAreOneStep() throws {
        let fixture = try makeUnfocusedFixture()
        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.beginUndoGrouping()
        for (index, character) in ["臺", "北", "!"].enumerated() {
            fixture.textView.insertText(
                character,
                replacementRange: NSRange(location: Self.headingEnd + index, length: 0)
            )
        }
        undoManager.endUndoGrouping()
        XCTAssertEqual(fixture.model.revision, 3)

        XCTAssertEqual(undoAll(in: fixture), 1)
        XCTAssertEqual(fixture.model.source, Self.source)
        undoManager.redo()
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 world臺北!\n\nTail\n")
    }

    func testReplacingAndDeletingARangeAreUndone() throws {
        let fixture = try makeUnfocusedFixture()
        let world = (Self.source as NSString).range(of: "world")
        fixture.textView.insertText("世界", replacementRange: world)
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 世界\n\nTail\n")
        fixture.textView.insertText("", replacementRange: NSRange(location: 2, length: 3))
        XCTAssertEqual(fixture.model.source, "#  世界\n\nTail\n")

        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 世界\n\nTail\n")
        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, Self.source)
    }

    private func makeUnfocusedFixture() throws -> EditorReplaceBatchSpikeSupport.Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: Self.source)
        XCTAssertTrue(fixture.window.makeFirstResponder(nil))
        XCTAssertFalse(fixture.window.firstResponder === fixture.textView)
        return fixture
    }

    private func undoAll(in fixture: EditorReplaceBatchSpikeSupport.Fixture) -> Int {
        var steps = 0
        while fixture.textView.undoManager?.canUndo == true, steps < 10 {
            fixture.textView.undoManager?.undo()
            steps += 1
        }
        return steps
    }
}
