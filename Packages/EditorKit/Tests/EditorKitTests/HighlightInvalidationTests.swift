import AppKit
@testable import EditorKit
import STTextView
import XCTest

@MainActor
final class HighlightInvalidationTests: XCTestCase {
    func testReapplyingPlainStyleOnlyEditsTheChangedPartOfAMultilineRun() throws {
        let body = String(repeating: "ordinary text\n", count: 32) + "🐦" + String(repeating: "more text\n", count: 32)
        let textView = STTextView(frame: .zero)
        let prefix = "前言\n"
        textView.text = prefix + body + "後記\n"
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        let range = NSRange(location: prefix.utf16.count, length: body.utf16.count)
        let plain = NSAttributedString(string: body, attributes: [.font: MarkdownSyntaxHighlighter.defaultFont])
        let presentation = HighlightedText(revision: 1, range: range, text: AttributedString(plain))
        XCTAssertTrue(MarkdownTextView.applyHighlightedText(presentation, to: textView))
        let expected = NSAttributedString(attributedString: storage)
        let bird = (storage.string as NSString).range(of: "🐦")
        for change in [
            NSRange(location: range.location, length: 1),
            bird,
            NSRange(location: NSMaxRange(range) - 2, length: 2),
        ] {
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: change)
            let edits = observeEdits(in: storage) {
                XCTAssertTrue(MarkdownTextView.applyHighlightedText(presentation, to: textView))
            }
            XCTAssertEqual(edits, [change])
            XCTAssertTrue(storage.isEqual(to: expected))
        }
        XCTAssertTrue(observeEdits(in: storage) {
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(presentation, to: textView))
        }.isEmpty)
    }

    func testRemovingAHeadingLeavesFollowingPlainParagraphsAlone() throws {
        let textView = STTextView(frame: .zero)
        let body = "Title\n" + String(repeating: "ordinary paragraph\n", count: 60)
        textView.text = "# " + body
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        func applySyntax() {
            let highlight = MarkdownSyntaxHighlighter().highlight(
                storage.string, fileKind: .markdown, visibleRange: NSRange(location: 0, length: storage.length)
            )
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(
                HighlightedText(revision: 1, range: highlight.range, text: highlight.text), to: textView
            ))
        }
        applySyntax()
        textView.insertText("", replacementRange: NSRange(location: 0, length: 2))
        XCTAssertEqual(storage.string, body)
        let edits = observeEdits(in: storage, applySyntax)
        XCTAssertFalse(edits.isEmpty)
        XCTAssertTrue(edits.allSatisfy { NSMaxRange($0) <= "Title\n".utf16.count }, "Unexpected edits \(edits)")
        XCTAssertTrue(observeEdits(in: storage, applySyntax).isEmpty)
    }

    private func observeEdits(in storage: NSTextStorage, _ apply: () -> Void) -> [NSRange] {
        var edits: [NSRange] = []
        let record: @MainActor () -> Void = { edits.append(storage.editedRange) }
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.willProcessEditingNotification, object: storage, queue: nil
        ) { _ in
            MainActor.assumeIsolated { record() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        apply()
        return edits
    }
}
