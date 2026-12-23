import AppKit
@testable import EditorKit
import STTextView
import XCTest

/// Cut and Edit ▸ Delete over several ranges delete all of them or none: App can refuse the
/// edit, hold a newer source than the view, or the view can hold an IME composition.
@MainActor
final class EditorSelectionDeletionRefusalTests: XCTestCase {
    private typealias Support = EditorSelectionDeletionTestSupport

    private let source = "one two three four"
    private let one = NSRange(location: 0, length: 3)
    private let three = NSRange(location: 8, length: 5)

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testRejectedPublicationDeletesNothingAndLeavesNoUndoStep() throws {
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [NSRange(location: 18, length: 0)])
            let undoManager = try XCTUnwrap(fixture.textView.undoManager)
            fixture.textView.insertText("!", replacementRange: .notFound)
            try Support.select([one, three], in: fixture)
            fixture.model.rejectsPublications = true
            let publications = fixture.model.publications.count

            command.perform(in: fixture.textView)

            XCTAssertEqual(Support.text(in: fixture), source + "!")
            XCTAssertEqual(fixture.model.source, source + "!")
            XCTAssertEqual(fixture.model.publications.count, publications + 1)
            XCTAssertEqual(Support.selections(in: fixture), [one, three])
            XCTAssertTrue(undoManager.isUndoRegistrationEnabled)

            // The same command works once App accepts it, and Undo has no empty step.
            fixture.model.rejectsPublications = false
            command.perform(in: fixture.textView)
            XCTAssertEqual(fixture.model.source, " two  four!")
            undoManager.undo()
            XCTAssertEqual(fixture.model.source, source + "!")
            undoManager.undo()
            XCTAssertEqual(fixture.model.source, source)
            XCTAssertFalse(undoManager.canUndo)
        }
    }

    func testRejectedPublicationPreservesGroupedRangesAndAffinity() throws {
        let fixture = try Support.makeFixture(source, selecting: [one, three], inOneSelection: true)
        let layout = fixture.textView.textLayoutManager
        let ranges = try XCTUnwrap(layout.textSelections.first).textRanges
        let content = fixture.textView.textContentManager
        let end = content.documentRange.endLocation
        let caret = NSTextSelection(end, affinity: .downstream)
        caret.secondarySelectionLocation = content.location(content.documentRange.location, offsetBy: 8)
        layout.textSelections = [NSTextSelection(ranges, affinity: .upstream, granularity: .word), caret]
        fixture.model.rejectsPublications = true

        fixture.textView.delete(nil)

        XCTAssertEqual(Support.text(in: fixture), source)
        XCTAssertEqual(Support.selections(in: fixture), [one, three, NSRange(location: 18, length: 0)])
        XCTAssertEqual(layout.textSelections.map(\.textRanges.count), [2, 1])
        XCTAssertEqual(layout.textSelections.last?.affinity, .downstream)
        let secondary = try XCTUnwrap(layout.textSelections.last?.secondarySelectionLocation)
        XCTAssertEqual(content.offset(from: content.documentRange.location, to: secondary), 8)
        XCTAssertEqual(layout.textSelections.first?.affinity, .upstream)
        XCTAssertEqual(layout.textSelections.first?.granularity, .word)
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testRejectedWriterActivationDeletesNothing() throws {
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [one, three])
            fixture.model.rejectsWriterActivations = true

            command.perform(in: fixture.textView)

            XCTAssertEqual(Support.text(in: fixture), source)
            XCTAssertEqual(fixture.model.publications, [])
            XCTAssertEqual(Support.selections(in: fixture), [one, three])
            XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
        }
    }

    /// The first range used to install App's newer source, and the next one was then deleted
    /// from it at its old offset.
    func testOutdatedViewInstallsTheNewerSourceAndDeletesNothing() throws {
        let newer = "zero one two three four"
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [one, three])
            fixture.model.source = newer
            fixture.model.revision = 5

            command.perform(in: fixture.textView)

            XCTAssertEqual(Support.text(in: fixture), newer)
            XCTAssertEqual(fixture.model.source, newer)
            XCTAssertEqual(fixture.model.revision, 5)
            XCTAssertEqual(fixture.model.publications, [])
            XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
        }
    }

    /// Rename and Move advance App's revision and keep the text, so the offsets still hold.
    func testNewerRevisionOfTheSameSourceStillDeletesEveryRange() throws {
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [one, three])
            fixture.model.revision = 5

            command.perform(in: fixture.textView)

            XCTAssertEqual(Support.text(in: fixture), " two  four")
            XCTAssertEqual(fixture.model.publications, [" two  four"])
        }
    }

    /// Zhuyin. Each deletion used to end the composition first, which moved the ranges.
    func testCompositionStaysAndNothingIsDeleted() throws {
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [NSRange(location: 0, length: 0)])
            fixture.textView.setMarkedText(
                "ㄊㄞ",
                selectedRange: NSRange(location: 2, length: 0),
                replacementRange: .notFound
            )
            let ranges = [NSRange(location: 2, length: 3), NSRange(location: 10, length: 5)]
            try Support.select(ranges, in: fixture)

            command.perform(in: fixture.textView)

            XCTAssertEqual(Support.text(in: fixture), "ㄊㄞ" + source)
            XCTAssertEqual(fixture.textView.markedRange(), NSRange(location: 0, length: 2))
            XCTAssertEqual(Support.selections(in: fixture), ranges)
            XCTAssertEqual(fixture.model.publications, [])

            fixture.textView.insertText("台", replacementRange: .notFound)
            XCTAssertEqual(fixture.model.source, "台" + source)
        }
    }

    func testReadOnlyEditorDeletesNothing() throws {
        let fixture = try Support.makeFixture(source, selecting: [one, three])
        fixture.textView.isEditable = false

        fixture.textView.delete(nil)

        XCTAssertEqual(Support.text(in: fixture), source)
        XCTAssertEqual(fixture.model.publications, [])
    }
}
