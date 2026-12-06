import AppKit
@testable import EditorKit
import XCTest

/// `AXStringForRange` and `AXAttributedStringForRange` must answer as `NSTextView` does:
/// nil for a range outside the document, an empty string (and no attributed string) for an
/// empty range inside it, and the source text otherwise. STTextView 2.4.1 overflowed on
/// `{NSNotFound, n > 0}`, which traps the test process, and returned the whole document for
/// `{NSNotFound, 0}` or a location past the end.
@MainActor
final class EditorAccessibilityStringTests: XCTestCase {
    /// UTF-16 length 11.
    private let source = "Hello\nworld"

    func testNotFoundLocationReturnsNil() {
        assertNoText(NSRange(location: NSNotFound, length: 0))
    }

    func testNotFoundLocationWithALengthReturnsNil() {
        assertNoText(NSRange(location: NSNotFound, length: 3))
    }

    func testLocationPastTheEndReturnsNil() {
        assertNoText(NSRange(location: 12, length: 0))
        assertNoText(NSRange(location: 500, length: 0))
        assertNoText(NSRange(location: 500, length: 3))
    }

    func testLengthRunningPastTheEndReturnsNil() {
        // `NSTextView` returns nil here rather than the part inside the document.
        assertNoText(NSRange(location: 8, length: 10))
        assertNoText(NSRange(location: 10, length: 2))
        assertNoText(NSRange(location: 0, length: Int.max))
        // `location + length` overflows here without an `NSNotFound` location.
        assertNoText(NSRange(location: 1, length: Int.max))
    }

    func testNegativeComponentsReturnNil() {
        // A bridged `NSUInteger` with bit 63 set arrives as a negative `Int`.
        assertNoText(NSRange(location: -1, length: 0))
        assertNoText(NSRange(location: -1, length: 3))
        assertNoText(NSRange(location: 0, length: -1))
        assertNoText(NSRange(location: 5, length: -1))
    }

    func testEmptyRangeInsideTheDocumentReturnsAnEmptyString() {
        for location in [0, 3, 11] {
            let range = NSRange(location: location, length: 0)
            let textView = makeTextView()

            XCTAssertEqual(textView.accessibilityString(for: range), "", "\(range)")
            XCTAssertNil(textView.accessibilityAttributedString(for: range), "\(range)")
        }
    }

    func testRangeInsideTheDocumentReturnsItsText() {
        let textView = makeTextView()

        for (range, expected) in [
            (NSRange(location: 6, length: 5), "world"),
            (NSRange(location: 4, length: 3), "o\nw"),
            (NSRange(location: 0, length: 11), source),
        ] {
            XCTAssertEqual(textView.accessibilityString(for: range), expected, "\(range)")
            XCTAssertEqual(textView.accessibilityAttributedString(for: range)?.string, expected, "\(range)")
        }
    }

    func testDocumentLengthIsCountedInUTF16Units() {
        // "😀" is two UTF-16 units, so the document is 4 units long, not 3 characters.
        let emojiSource = "a😀b"
        let textView = makeTextView(source: emojiSource)

        for (range, expected) in [
            (NSRange(location: 1, length: 2), "😀"),
            (NSRange(location: 1, length: 3), "😀b"),
        ] {
            XCTAssertEqual(textView.accessibilityString(for: range), expected, "\(range)")
            XCTAssertEqual(textView.accessibilityAttributedString(for: range)?.string, expected, "\(range)")
        }
        XCTAssertEqual(textView.accessibilityString(for: NSRange(location: 4, length: 0)), "")
        XCTAssertNil(textView.accessibilityAttributedString(for: NSRange(location: 4, length: 0)))
        assertNoText(NSRange(location: 1, length: 4), source: emojiSource)
        assertNoText(NSRange(location: 5, length: 0), source: emojiSource)
    }

    func testEmptyDocumentAnswersOnlyTheEmptyRangeAtZero() {
        let textView = makeTextView(source: "")

        XCTAssertEqual(textView.accessibilityString(for: NSRange(location: 0, length: 0)), "")
        XCTAssertNil(textView.accessibilityAttributedString(for: NSRange(location: 0, length: 0)))
        assertNoText(NSRange(location: NSNotFound, length: 0), source: "")
        assertNoText(NSRange(location: 0, length: 1), source: "")
        assertNoText(NSRange(location: 1, length: 0), source: "")
    }

    private func assertNoText(
        _ range: NSRange,
        source: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let textView = makeTextView(source: source)

        XCTAssertNil(textView.accessibilityString(for: range), "\(range)", file: file, line: line)
        XCTAssertNil(textView.accessibilityAttributedString(for: range), "\(range)", file: file, line: line)
    }

    private func makeTextView(source: String? = nil) -> MarkdownSTTextView {
        let textView = MarkdownSTTextView(frame: .zero)
        textView.text = source ?? self.source
        return textView
    }
}
