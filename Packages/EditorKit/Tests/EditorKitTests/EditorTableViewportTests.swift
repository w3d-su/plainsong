import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditorTableViewportTests: XCTestCase {
    func testTabKeepsFinalEmojiCellVisibleAfterViewportHighlight() throws {
        let source = "甲|乙\n\u{3000}---|---\n" + String(repeating: "😀|😀\n", count: 1024) + "字|😀"
        let editor = try EditorLineNumberGutterTestSupport.makeEditor(source)
        defer { editor.window.close() }
        let view = editor.textView
        let coordinator = MarkdownTextViewCoordinator(text: .constant(source), selection: .constant(nil))
        view.textDelegate = coordinator
        defer { withExtendedLifetime(coordinator) {} }
        editor.window.makeFirstResponder(view)
        let end = source.utf16.count

        func highlightViewport(revision: Int) throws {
            let viewport = try XCTUnwrap(MarkdownTextView.visibleTextRange(of: view))
            let result = MarkdownSyntaxHighlighter().highlight(
                source, fileKind: .markdown, visibleRange: EditorHighlightViewport.padded(viewport)
            )
            let highlight = HighlightedText(revision: revision, range: result.range, text: result.text)
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(highlight, to: view))
        }

        func checkSelection(_ selection: NSRange, row: Int, line: UInt = #line) throws {
            let labels = try EditorLineNumberGutterTestSupport.drawnLabels(editor)
            XCTAssertEqual(view.selectedRange(), selection, line: line)
            XCTAssertTrue(labels.contains { $0.number == row }, "Expected row \(row) in the gutter", line: line)
            let range = try XCTUnwrap(view.textLayoutManager.textSelections.last?.textRanges.last)
            var frame: NSRect?
            view.textLayoutManager.enumerateTextSegments(in: range, type: .standard, options: []) { _, rect, _, _ in
                frame = rect
                return false
            }
            let segment = try XCTUnwrap(frame, line: line)
            XCTAssertTrue(view.visibleRect.contains(segment), "\(segment) outside \(view.visibleRect)", line: line)
        }

        // Apply the two debounced highlights explicitly, without racing the scheduler.
        try highlightViewport(revision: 1)
        view.layoutSubtreeIfNeeded()
        view.moveToEndOfDocument(nil)
        view.layoutSubtreeIfNeeded()
        view.moveToBeginningOfLine(nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.selectedRange(), NSRange(location: end - 4, length: 0))
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: view))
        try highlightViewport(revision: 2)
        let style = storage.attribute(.paragraphStyle, at: end - 1, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style, view.defaultParagraphStyle)

        view.insertTab(nil)
        try checkSelection(NSRange(location: end - 2, length: 2), row: 1027)
        view.insertBacktab(nil)
        try checkSelection(NSRange(location: end - 4, length: 1), row: 1027)
        view.insertBacktab(nil)
        try checkSelection(NSRange(location: end - 7, length: 2), row: 1026)
        XCTAssertEqual(view.text, source)
    }
}
