import AppKit
@testable import EditorKit
import XCTest

/// An assistive client that sets `AXSelectedTextRange` outside the document must leave the
/// selection alone, as `NSTextView` does, instead of reaching STTextView 2.4.1's
/// `assertionFailure()`. `swift test` builds STTextView for debugging, so without the guard
/// these tests trap the test process (EXC_BREAKPOINT) rather than fail an assertion.
@MainActor
final class EditorAccessibilitySelectionTests: XCTestCase {
    /// UTF-16 length 11.
    private let source = "Hello\nworld"
    private let initialSelection = NSRange(location: 2, length: 1)

    func testNotFoundLocationLeavesTheSelectionUnchanged() {
        // What computer use sends for a click to the right of the last line.
        assertIgnored(NSRange(location: NSNotFound, length: 0))
    }

    func testNotFoundLocationWithALengthLeavesTheSelectionUnchanged() {
        assertIgnored(NSRange(location: NSNotFound, length: 3))
    }

    func testLocationPastTheEndLeavesTheSelectionUnchanged() {
        assertIgnored(NSRange(location: 12, length: 0))
        assertIgnored(NSRange(location: 500, length: 3))
    }

    func testLengthRunningPastTheEndLeavesTheSelectionUnchanged() {
        assertIgnored(NSRange(location: 8, length: 10))
        assertIgnored(NSRange(location: 0, length: Int.max))
    }

    func testCaretAtTheDocumentEndIsApplied() {
        let textView = makeTextView()

        textView.setAccessibilitySelectedTextRange(NSRange(location: 11, length: 0))

        XCTAssertEqual(textView.selectedRange(), NSRange(location: 11, length: 0))
    }

    func testRangeInsideTheDocumentIsApplied() {
        let textView = makeTextView()

        textView.setAccessibilitySelectedTextRange(NSRange(location: 6, length: 5))

        XCTAssertEqual(textView.selectedRange(), NSRange(location: 6, length: 5))
        XCTAssertEqual(textView.accessibilitySelectedText(), "world")
    }

    func testDocumentLengthIsCountedInUTF16Units() {
        // "😀" is two UTF-16 units, so the document is 4 units long, not 3 characters.
        let textView = makeTextView(source: "a😀b")

        textView.setAccessibilitySelectedTextRange(NSRange(location: 4, length: 0))
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 4, length: 0))

        textView.setAccessibilitySelectedTextRange(NSRange(location: 5, length: 0))
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 4, length: 0))
    }

    func testEmptyDocumentAcceptsOnlyTheCaretAtZero() {
        let textView = makeTextView(source: "", selection: NSRange(location: 0, length: 0))

        textView.setAccessibilitySelectedTextRange(NSRange(location: NSNotFound, length: 0))
        textView.setAccessibilitySelectedTextRange(NSRange(location: 1, length: 0))
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))

        textView.setAccessibilitySelectedTextRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
    }

    private func assertIgnored(_ range: NSRange, file: StaticString = #filePath, line: UInt = #line) {
        let textView = makeTextView()

        textView.setAccessibilitySelectedTextRange(range)

        XCTAssertEqual(textView.selectedRange(), initialSelection, file: file, line: line)
        XCTAssertEqual(textView.accessibilitySelectedTextRange(), initialSelection, file: file, line: line)
    }

    private func makeTextView(source: String? = nil, selection: NSRange? = nil) -> MarkdownSTTextView {
        let textView = MarkdownSTTextView(frame: .zero)
        textView.text = source ?? self.source
        textView.textSelection = selection ?? initialSelection
        return textView
    }
}
