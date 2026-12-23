import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

/// Cut and Edit ▸ Delete over several selected ranges. STTextView deletes them from first to
/// last at their old offsets, which turned `one two three four` with `one` and `three`
/// selected into ` two thrur`. They must be one edit that App accepts or refuses as a whole.
@MainActor
final class EditorSelectionDeletionTests: XCTestCase {
    private typealias Support = EditorSelectionDeletionTestSupport

    private let source = "one two three four"
    private let one = NSRange(location: 0, length: 3)
    private let three = NSRange(location: 8, length: 5)

    private struct Case {
        let source: String
        let ranges: [NSRange]
        let expected: String

        init(_ source: String, _ ranges: [NSRange], _ expected: String) {
            self.source = source
            self.ranges = ranges
            self.expected = expected
        }
    }

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testInvalidRangeRejectsTheEntirePlanBeforeComputingAnyEndpoints() {
        let storage = NSAttributedString(string: source)
        for invalid in [
            NSRange(location: NSNotFound, length: 1),
            NSRange(location: -1, length: 1),
            NSRange(location: 2, length: -1),
            NSRange(location: 2, length: Int.max),
            NSRange(location: storage.length, length: 1),
            NSRange(location: storage.length + 1, length: 0),
        ] {
            XCTAssertNil(EditorSelectionDeletion(selections: [one, invalid, three], in: storage))
        }
    }

    func testMenuValidationLooksPastATrailingCaretAndRespectsReadOnlyEditors() throws {
        let caret = NSRange(location: 18, length: 0)
        let fixture = try Support.makeFixture(source, selecting: [one, caret])
        let view = fixture.textView
        let menu = view as NSMenuItemValidation
        let interface = view as NSUserInterfaceValidations
        for selector in [#selector(NSText.cut(_:)), #selector(NSText.delete(_:)), #selector(NSText.copy(_:))] {
            let item = NSMenuItem(title: "", action: selector, keyEquivalent: "")
            XCTAssertTrue(menu.validateMenuItem(item))
            XCTAssertTrue(interface.validateUserInterfaceItem(item))
            view.isEditable = false
            XCTAssertEqual(menu.validateMenuItem(item), selector == #selector(NSText.copy(_:)))
            view.isEditable = true
            try Support.select([caret, NSRange(location: 4, length: 0)], in: fixture)
            XCTAssertFalse(menu.validateMenuItem(item))
            try Support.select([one, caret], in: fixture)
        }
        let selectAll = NSMenuItem(title: "", action: #selector(NSText.selectAll(_:)), keyEquivalent: "")
        XCTAssertTrue(menu.validateMenuItem(selectAll))
    }

    func testUndoSelectsTheLastDeletedRangeInSelectionOrderEvenWithATrailingCaret() throws {
        for command in SelectionDeletionCommand.allCases {
            for ranges in [[one], [one, three], [three, one]] {
                let fixture = try Support.makeFixture(
                    source, selecting: ranges + [NSRange(location: 18, length: 0)]
                )
                let manager = try XCTUnwrap(fixture.textView.undoManager)
                command.perform(in: fixture.textView)
                let edited = Support.text(in: fixture)
                XCTAssertNotEqual(edited, source)
                manager.undo()
                XCTAssertEqual(Support.text(in: fixture), source)
                XCTAssertEqual(Support.selections(in: fixture), try [XCTUnwrap(ranges.last)])
                XCTAssertFalse(manager.canUndo)
                manager.redo()
                XCTAssertEqual(Support.text(in: fixture), edited)
                XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: 0, length: 0)])
            }
        }
    }

    func testEverySelectedRangeIsDeletedAsOnePublication() throws {
        for command in SelectionDeletionCommand.allCases {
            for inOneSelection in [false, true] {
                let label = "\(command), one selection: \(inOneSelection)"
                let fixture = try Support.makeFixture(
                    source, selecting: [one, three], inOneSelection: inOneSelection
                )

                command.perform(in: fixture.textView)

                XCTAssertEqual(Support.text(in: fixture), " two  four", label)
                XCTAssertEqual(fixture.model.source, " two  four", label)
                XCTAssertEqual(fixture.model.publications, [" two  four"], label)
                // One caret at the first range, as after the Delete key.
                XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: 0, length: 0)], label)
            }
        }
    }

    func testRangesAreExactInUnicodeAdjacentAndUnorderedSelections() throws {
        let chinese = "你好，世界。再見，朋友。"
        let emoji = "a👨‍👩‍👧‍👦b🇹🇼c👍🏽d"
        let lines = "first\r\nsecond\r\nthird\r\n"
        let cases = [
            Case(chinese, Support.ranges(of: "世界", "朋友", in: chinese), "你好，。再見，。"),
            Case(emoji, Support.ranges(of: "👨‍👩‍👧‍👦", "👍🏽", in: emoji), "ab🇹🇼cd"),
            Case(emoji, Support.ranges(of: "🇹🇼", "👨‍👩‍👧‍👦", in: emoji), "abc👍🏽d"),
            Case(lines, Support.ranges(of: "first\r\n", "third\r\n", in: lines), "second\r\n"),
            // Adjacent, and the same the other way round.
            Case(source, Support.ranges(of: "one", " two", in: source), " three four"),
            Case(source, Support.ranges(of: " two", "one", in: source), " three four"),
            // Three ranges, out of order, that reach both ends of the document.
            Case(source, Support.ranges(of: "four", "one", "two", in: source), "  three "),
            // Everything, in two pieces.
            Case(source, Support.ranges(of: "one two", " three four", in: source), ""),
            // Overlapping ranges delete their union once.
            Case(source, Support.ranges(of: "one two", "two three", in: source), " four"),
            // A caret next to a selection deletes nothing of its own.
            Case(source, [one, NSRange(location: 10, length: 0)], " two three four"),
            Case(source, [NSRange(location: 1, length: 0), three], "one two  four"),
        ]
        for command in SelectionDeletionCommand.allCases {
            for (index, entry) in cases.enumerated() {
                let label = "\(command), case \(index)"
                let fixture = try Support.makeFixture(entry.source, selecting: entry.ranges)

                command.perform(in: fixture.textView)

                XCTAssertEqual(Support.text(in: fixture), entry.expected, label)
                XCTAssertEqual(fixture.model.source, entry.expected, label)
                XCTAssertEqual(fixture.model.publications.count, 1, label)

                fixture.textView.undoManager?.undo()
                XCTAssertEqual(Support.text(in: fixture), entry.source, label)
                XCTAssertFalse(fixture.textView.undoManager?.canUndo == true, label)
            }
        }
    }

    func testCutPutsTheSameContentOnThePasteboardAsCopy() throws {
        func contents(after command: (MarkdownSTTextView) -> Void) throws -> (string: String?, rtf: Data?) {
            let fixture = try Support.makeFixture(source, selecting: [three, one])
            var result: (String?, Data?)
            PrivateGeneralPasteboard.replacing { pasteboard in
                command(fixture.textView)
                result = (pasteboard.string(forType: .string), pasteboard.data(forType: .rtf))
            }
            return result
        }

        let copied = try contents { $0.copy(nil) }
        let cut = try contents { $0.cut(nil) }

        XCTAssertEqual(cut.string, "one\nthree")
        XCTAssertEqual(cut.string, copied.string)
        XCTAssertNotNil(cut.rtf)
        XCTAssertEqual(cut.rtf, copied.rtf)
    }

    func testOneUndoRestoresEveryRangeAndKeepsEarlierHistory() throws {
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [NSRange(location: 18, length: 0)])
            let undoManager = try XCTUnwrap(fixture.textView.undoManager)
            fixture.textView.insertText("!", replacementRange: .notFound)
            try Support.select([one, three], in: fixture)

            command.perform(in: fixture.textView)
            XCTAssertEqual(Support.text(in: fixture), " two  four!")

            undoManager.undo()
            XCTAssertEqual(Support.text(in: fixture), source + "!")
            XCTAssertEqual(fixture.model.source, source + "!")
            // The last selected range, never the unselected text between the ranges.
            XCTAssertEqual(Support.selections(in: fixture), [three])
            undoManager.undo()
            XCTAssertEqual(Support.text(in: fixture), source)
            XCTAssertFalse(undoManager.canUndo)

            undoManager.redo()
            XCTAssertEqual(Support.text(in: fixture), source + "!")
            undoManager.redo()
            XCTAssertEqual(Support.text(in: fixture), " two  four!")
            XCTAssertEqual(fixture.model.source, " two  four!")
            XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: 0, length: 0)])
            XCTAssertFalse(undoManager.canRedo)
        }
    }

    func testCaretsWithNothingSelectedChangeNothing() throws {
        for command in SelectionDeletionCommand.allCases {
            for carets in [[4], [4, 9]] {
                let ranges = carets.map { NSRange(location: $0, length: 0) }
                let fixture = try Support.makeFixture(source, selecting: [NSRange(location: 18, length: 0)])
                let undoManager = try XCTUnwrap(fixture.textView.undoManager)
                fixture.textView.insertText("!", replacementRange: .notFound)
                undoManager.undo()
                try Support.select(ranges, in: fixture)
                let publications = fixture.model.publications.count

                command.perform(in: fixture.textView)

                XCTAssertEqual(Support.text(in: fixture), source)
                XCTAssertEqual(fixture.model.publications.count, publications)
                XCTAssertEqual(Support.selections(in: fixture), ranges)
                XCTAssertFalse(undoManager.canUndo)
                XCTAssertTrue(undoManager.canRedo, "a command that changed nothing must keep Redo")
            }
        }
    }

    /// One range stays on STTextView's path: same text, caret, publication and Undo.
    func testOneSelectedRangeStillUsesTheNativeDeletion() throws {
        for command in SelectionDeletionCommand.allCases {
            let fixture = try Support.makeFixture(source, selecting: [three])
            let undoManager = try XCTUnwrap(fixture.textView.undoManager)

            command.perform(in: fixture.textView)

            XCTAssertEqual(fixture.model.publications, ["one two  four"])
            XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: 8, length: 0)])
            undoManager.undo()
            XCTAssertEqual(Support.text(in: fixture), source)
            XCTAssertEqual(Support.selections(in: fixture), [three])
            XCTAssertFalse(undoManager.canUndo)
        }
    }

    /// The text between the ranges is written again, so its highlighting and folds must
    /// survive: the storage ends up exactly as after the Delete key, which leaves that text
    /// alone.
    func testWYSIWYGFoldsAndHighlightingBetweenTheRangesStay() throws {
        let markdown = "**bold** keeps *this* and `code` ends"
        let ranges = Support.ranges(of: "**bold**", "`code`", in: markdown)
        func storage(after command: (MarkdownSTTextView) -> Void) throws -> NSAttributedString {
            let caret = NSRange(location: (markdown as NSString).length, length: 0)
            let fixture = try Support.makeFixture(markdown, selecting: [caret], enableWYSIWYG: true)
            EditorReplaceBatchSpikeSupport.applyPresentation(
                markdown, selection: caret, revision: 1, to: fixture.textView
            )
            try Support.select(ranges, in: fixture)
            command(fixture.textView)
            XCTAssertEqual(fixture.model.source, " keeps *this* and  ends")
            return try NSAttributedString(attributedString: XCTUnwrap(
                MarkdownTextView.textStorage(of: fixture.textView)
            ))
        }

        let deleted = try storage { $0.delete(nil) }

        XCTAssertEqual(deleted, try storage { $0.deleteBackward(nil) })
        let folded = (deleted.string as NSString).range(of: "*")
        XCTAssertTrue(WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes(
            deleted.attributes(at: folded.location, effectiveRange: nil)
        ))
    }

    func testEditorWithoutASourceContractDeletesEveryRange() throws {
        final class Box { var text = "one two three four" }
        let box = Box()
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        textView.text = source
        let representable = MarkdownTextView(
            text: Binding(get: { box.text }, set: { box.text = $0 }),
            styledText: nil,
            selection: .constant(nil),
            showsLineNumbers: false
        )
        let coordinator = representable.makeCoordinator()
        textView.textDelegate = coordinator
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        storage.addAttribute(.underlineStyle, value: 1, range: NSRange(location: 4, length: 3))
        textView.selectRanges([one, three, NSRange(location: 18, length: 0)])

        textView.delete(nil)

        XCTAssertEqual(MarkdownTextView.textStorage(of: textView)?.string, " two  four")
        XCTAssertEqual(box.text, " two  four")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(storage.attribute(.underlineStyle, at: 1, effectiveRange: nil) as? Int, 1)
        textView.undoManager?.undo()
        XCTAssertEqual(box.text, source)
        XCTAssertEqual(textView.selectedRange(), three)
        textView.undoManager?.redo()
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
    }
}
