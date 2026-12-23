import AppKit
@testable import EditorKit
import STTextView
import XCTest

/// Dragging selected text inside the editor. STTextView deletes the selection and then
/// inserts at an offset it corrects only for text that ends before the drop, so a drop inside
/// the selection lost the text (`one two three four`, `four` dropped on itself) or put it in
/// the middle of the next word (`one two  fthreeour`).
@MainActor
final class EditorTextDragTests: XCTestCase {
    private typealias Support = EditorTextDragTestSupport

    private let source = "one two three four"
    private let three = NSRange(location: 8, length: 5)
    private let four = NSRange(location: 14, length: 4)

    private struct Move {
        let range: NSRange
        let offset: Int
        let expected: String
        let caret: Int

        init(_ range: NSRange, to offset: Int, _ expected: String, caret: Int) {
            self.range = range
            self.offset = offset
            self.expected = expected
            self.caret = caret
        }
    }

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    /// Every offset from the start to the end of the dragged text, both edges included.
    func testDropOnTheDraggedTextChangesNothing() throws {
        let chinese = "你好，世界。再見。"
        let emoji = "a👨‍👩‍👧‍👦b🇹🇼c"
        let lines = "first\r\nsecond\r\nthird\r\n"
        let cases: [(String, NSRange)] = [
            (source, four),
            (source, three),
            (source, NSRange(location: 0, length: 3)),
            (source, NSRange(location: 0, length: 18)),
            (chinese, (chinese as NSString).range(of: "世界")),
            (emoji, (emoji as NSString).range(of: "👨‍👩‍👧‍👦b🇹🇼")),
            (lines, (lines as NSString).range(of: "first\r\nsecond\r\n")),
        ]
        for enableWYSIWYG in [false, true] {
            for (text, range) in cases {
                let fixture = try Support.makeFixture(text, selecting: range, enableWYSIWYG: enableWYSIWYG)
                for offset in range.location ... NSMaxRange(range) {
                    let label = "\(text.debugDescription), \(range) at \(offset), WYSIWYG \(enableWYSIWYG)"

                    XCTAssertFalse(try Support.drag(in: fixture.textView, to: offset), label)

                    XCTAssertEqual(Support.text(in: fixture), text, label)
                    XCTAssertEqual(fixture.model.source, text, label)
                    XCTAssertEqual(fixture.model.publications, [], label)
                    XCTAssertEqual(Support.selections(in: fixture), [range], label)
                    XCTAssertFalse(fixture.textView.undoManager?.canUndo == true, label)
                }
            }
        }
    }

    func testDropOnTheDraggedTextKeepsUndoAndRedo() throws {
        let fixture = try Support.makeFixture(source, selecting: NSRange(location: 18, length: 0))
        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        fixture.textView.insertText("!", replacementRange: .notFound)
        fixture.textView.textSelection = four

        try Support.drag(in: fixture.textView, to: 16)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, source, "Undo reaches the typing before the drag")
        XCTAssertFalse(undoManager.canUndo)

        fixture.textView.textSelection = four
        try Support.drag(in: fixture.textView, to: 16)
        XCTAssertTrue(undoManager.canRedo)
        undoManager.redo()
        XCTAssertEqual(fixture.model.source, source + "!")
    }

    /// The selection keeps its direction, which Shift-arrow extends from, and its typing style.
    func testDropOnTheDraggedTextRestoresTheWholeSelection() throws {
        let fixture = try Support.makeFixture("# one\n\ntwo three", selecting: NSRange(location: 11, length: 0))
        let textView = fixture.textView
        let bold = NSFont.boldSystemFont(ofSize: 31)
        MarkdownTextView.textStorage(of: textView)?.addAttribute(
            .font, value: bold, range: NSRange(location: 0, length: 5)
        )
        textView.setWYSIWYGSelection(anchor: 5, activeEnd: 2)
        textView.typingAttributes[.font] = bold

        try Support.drag(in: textView, to: 3) {
            textView.textSelection = NSRange(location: 12, length: 0)
            XCTAssertNotEqual(textView.typingAttributes[.font] as? NSFont, bold)
        }

        XCTAssertEqual(textView.currentWYSIWYGSelectionExtension()?.anchor, 5)
        XCTAssertEqual(textView.currentWYSIWYGSelectionExtension()?.activeEnd, 2)
        XCTAssertEqual(textView.typingAttributes[.font] as? NSFont, bold)
    }

    /// The caret follows the pointer during a drag, over the dragged text and out again.
    func testDropPointComesFromThePointer() throws {
        func point(at offset: Int, in textView: MarkdownSTTextView) throws -> NSPoint {
            let window = try XCTUnwrap(textView.window)
            let rect = textView.firstRect(forCharacterRange: NSRange(location: offset, length: 1), actualRange: nil)
            return window.convertPoint(fromScreen: NSPoint(x: rect.minX + 1, y: rect.midY))
        }

        let inside = try Support.makeFixture(source, selecting: three)
        let insidePoints = try [2, 10].map { try point(at: $0, in: inside.textView) }
        XCTAssertFalse(try Support.drag(in: inside.textView, throughWindowPoints: insidePoints))
        XCTAssertEqual(Support.text(in: inside), source)
        XCTAssertEqual(Support.selections(in: inside), [three])

        let outside = try Support.makeFixture(source, selecting: three)
        let outsidePoints = try [10, 4].map { try point(at: $0, in: outside.textView) }
        XCTAssertTrue(try Support.drag(in: outside.textView, throughWindowPoints: outsidePoints))
        XCTAssertEqual(Support.text(in: outside), "one threetwo  four")
        XCTAssertEqual(Support.selections(in: outside), [NSRange(location: 9, length: 0)])
    }

    func testDropOutsideTheDraggedTextStillMovesIt() throws {
        let moves = [
            Move(three, to: 0, "threeone two  four", caret: 5),
            Move(three, to: 7, "one twothree  four", caret: 12),
            Move(three, to: 14, "one two  threefour", caret: 14),
            Move(three, to: 18, "one two  fourthree", caret: 18),
            Move(four, to: 0, "fourone two three ", caret: 4),
            Move(NSRange(location: 0, length: 3), to: 18, " two three fourone", caret: 18),
        ]
        for enableWYSIWYG in [false, true] {
            for entry in moves {
                let label = "\(entry.range) to \(entry.offset), WYSIWYG \(enableWYSIWYG)"
                let fixture = try Support.makeFixture(source, selecting: entry.range, enableWYSIWYG: enableWYSIWYG)
                let undoManager = try XCTUnwrap(fixture.textView.undoManager)

                XCTAssertTrue(try Support.drag(in: fixture.textView, to: entry.offset), label)

                XCTAssertEqual(Support.text(in: fixture), entry.expected, label)
                XCTAssertEqual(fixture.model.source, entry.expected, label)
                XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: entry.caret, length: 0)], label)
                undoManager.undo()
                XCTAssertEqual(Support.text(in: fixture), source, label)
                XCTAssertEqual(fixture.model.source, source, label)
                XCTAssertFalse(undoManager.canUndo, label)
                undoManager.redo()
                XCTAssertEqual(fixture.model.source, entry.expected, label)
            }
        }
    }

    func testDropWithFoldedMarkdownUsesRawSourceOffsetsAndKeepsDelimiters() throws {
        let markdown = "**one** two **三**"
        let range = (markdown as NSString).range(of: "**三**")
        let outside = NSRange(location: 8, length: 0)
        let fixture = try Support.makeFixture(markdown, selecting: outside, enableWYSIWYG: true)
        let view = fixture.textView
        EditorReplaceBatchSpikeSupport.applyPresentation(markdown, selection: outside, revision: 1, to: view)
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: view))
        func assertFolded() {
            for offset in [0, range.location, NSMaxRange(range) - 1] {
                XCTAssertTrue(WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes(
                    storage.attributes(at: offset, effectiveRange: nil)
                ))
            }
        }
        view.textSelection = range
        assertFolded()

        XCTAssertFalse(try Support.drag(in: view, to: range.location + 2))
        XCTAssertEqual(Support.selections(in: fixture), [range])
        XCTAssertEqual(fixture.model.publications, [])
        XCTAssertFalse(view.undoManager?.canUndo == true)
        assertFolded()

        XCTAssertTrue(try Support.drag(in: view, to: 0))
        XCTAssertEqual(fixture.model.source, "**三****one** two ")
        XCTAssertEqual(Support.text(in: fixture), fixture.model.source)
        view.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, markdown)
        XCTAssertFalse(view.undoManager?.canUndo == true)
    }

    func testExternalDropDiscardsBothSnapshotsOfInterruptedInternalDrag() throws {
        let fixture = try Support.makeFixture(source, selecting: four)
        let view = fixture.textView
        // AppKit never sent endedAt. Both the local and STTextView snapshots are live.
        _ = try Support.beginDrag(in: view)
        view.textSelection = NSRange(location: 16, length: 0)
        let other = try Support.makeFixture("NEW", selecting: NSRange(location: 0, length: 3))
        let info = EditorDraggingInfo(string: "NEW", source: other.textView, window: fixture.window)
        XCTAssertTrue(Support.dropFromOutside(info, in: view))
        XCTAssertNil(view.textDragOrigin)
        XCTAssertEqual(fixture.model.source, "one two three foNEWur")
        XCTAssertEqual(other.model.source, "NEW")

        view.textSelection = three
        _ = try Support.beginDrag(in: view)
        view.textSelection = NSRange(location: 10, length: 0)
        let url = URL(fileURLWithPath: "/tmp/picture.png")
        var dropped: [URL] = []
        view.imageFileDropHandler = { _, urls in
            dropped = urls
            return true
        }
        XCTAssertTrue(Support.dropFromOutside(EditorDraggingInfo(fileURL: url, window: fixture.window), in: view))
        XCTAssertNil(view.textDragOrigin)
        XCTAssertEqual(dropped.map(\.path), [url.path])
        XCTAssertEqual(fixture.model.source, "one two three foNEWur")
    }

    func testDropsFromOutsideTheEditorAreUnchanged() throws {
        let fixture = try Support.makeFixture(source, selecting: four)
        // An earlier drag inside the editor must leave nothing behind for the next drop.
        try Support.drag(in: fixture.textView, to: 16)
        fixture.textView.textSelection = NSRange(location: 16, length: 0)

        let text = EditorDraggingInfo(string: "NEW", window: fixture.window)
        XCTAssertTrue(Support.dropFromOutside(text, in: fixture.textView))
        XCTAssertEqual(fixture.model.source, "one two three foNEWur")

        var dropped: [URL] = []
        fixture.textView.imageFileDropHandler = { _, urls in
            dropped = urls
            return true
        }
        let url = URL(fileURLWithPath: "/tmp/picture.png")
        XCTAssertTrue(Support.dropFromOutside(
            EditorDraggingInfo(fileURL: url, window: fixture.window), in: fixture.textView
        ))
        XCTAssertEqual(dropped.map(\.path), [url.path])
        XCTAssertEqual(fixture.model.source, "one two three foNEWur")
    }
}
