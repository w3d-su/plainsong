import Foundation
@testable import MarkdownCore
import XCTest

/// `MarkdownFenceScanner.openingFenceNeedsClosing`: whether Enter after an opening fence
/// adds a closing fence, read the same from UTF-8 and UTF-16 storage.
final class MarkdownFenceScannerOpeningFenceTests: XCTestCase {
    func testOpeningFenceNeedsClosingRules() {
        for testCase in Self.cases {
            let (text, lineStart) = MarkdownFenceScannerTests.unmark(testCase.marked)

            for (variant, needsClosing) in MarkdownFenceScannerTests.allEncodings(of: text, { units in
                MarkdownFenceScanner.openingFenceNeedsClosing(
                    in: units,
                    lineStart: lineStart,
                    indentation: testCase.indentation,
                    afterTypingFence: testCase.afterTypingFence
                )
            }, string: { source in
                MarkdownFenceScanner.openingFenceNeedsClosing(
                    in: source,
                    lineStart: lineStart,
                    indentation: testCase.indentation,
                    afterTypingFence: testCase.afterTypingFence
                )
            }) {
                XCTAssertEqual(needsClosing, testCase.expected, "\(testCase.name) [\(variant)]")
            }
        }
    }

    func testOpeningFenceNeedsClosingRejectsOutOfRangeLines() {
        XCTAssertFalse(MarkdownFenceScanner.openingFenceNeedsClosing(in: "```", lineStart: 10))
        XCTAssertFalse(MarkdownFenceScanner.openingFenceNeedsClosing(in: "```", lineStart: -1))
        XCTAssertFalse(MarkdownFenceScanner.openingFenceNeedsClosing(in: "", lineStart: 0))
    }

    func testFenceCompletionRequiresAnExistingLineStart() {
        for indentation in [MarkdownFenceScanner.Indentation.commonMark, .anyWhitespace] {
            XCTAssertFalse(MarkdownFenceScanner.canStartFence(in: "", lineStart: 0, indentation: indentation))
            XCTAssertFalse(MarkdownFenceScanner.canStartFence(in: "a\r\n", lineStart: 3, indentation: indentation))
            XCTAssertFalse(MarkdownFenceScanner.canStartFence(in: "```", lineStart: -1, indentation: indentation))
            XCTAssertTrue(MarkdownFenceScanner.canStartFence(in: "```", lineStart: 0, indentation: indentation))
        }
    }

    func testFenceCompletionAtZeroSkipsOnlyClosedFrontmatter() {
        for indentation in [MarkdownFenceScanner.Indentation.commonMark, .anyWhitespace] {
            for source in ["---\n---\n", "\u{FEFF}+++\r\ntitle = '🌿'\r\n+++\r\n"] {
                XCTAssertFalse(MarkdownFenceScanner.canStartFence(in: source, lineStart: 0, indentation: indentation))
                XCTAssertTrue(MarkdownFenceScanner.canStartFence(
                    in: source + "```", lineStart: source.utf16.count, indentation: indentation
                ))
            }
            XCTAssertTrue(MarkdownFenceScanner.canStartFence(in: "---\nopen", lineStart: 0, indentation: indentation))
        }
    }
}

extension MarkdownFenceScannerOpeningFenceTests {
    struct Case {
        let name: String
        /// Source with `‸` at the start of the line Enter is pressed on.
        let marked: String
        var indentation: MarkdownFenceScanner.Indentation = .commonMark
        let afterTypingFence: Bool
        let expected: Bool

        init(
            _ name: String,
            _ marked: String,
            indentation: MarkdownFenceScanner.Indentation = .commonMark,
            afterTypingFence: Bool = false,
            _ expected: Bool
        ) {
            self.name = name
            self.marked = marked
            self.indentation = indentation
            self.afterTypingFence = afterTypingFence
            self.expected = expected
        }
    }

    static let cases: [Case] = [
        Case("bare fence at the end", "‸```", true),
        Case("BOM before a bare fence", "‸\u{FEFF}```", true),
        Case("second BOM is content", "‸\u{FEFF}\u{FEFF}```", false),
        Case("BOM does not indent the opener", "‸\u{FEFF}```sw\r\n    ```", indentation: .anyWhitespace, true),
        Case("three spaces can close after BOM", "‸\u{FEFF}```sw\r\n   ```", indentation: .anyWhitespace, false),
        Case("labelled fence at the end", "‸```swift", true),
        Case("labelled fence before an empty last line", "intro\n‸```swift\n", true),
        Case("opening line of a closed block", "‸```swift\nlet a = 1\n```", false),
        Case("opening line of a closed bare block", "‸```\nlet a = 1\n```", false),
        Case(
            "closed block before balanced blocks",
            "‸```swift\nlet a = 1\n```\n\n```js\nx\n```\n\n```\ny\n```",
            false
        ),
        Case("closed block before an unclosed bare block", "‸```swift\n\npara\n\n```\nx\n```", false),
        Case("closed block before an unclosed labelled block", "‸```swift\r\n😀\r\n```\r\n```js", false),
        Case("closed block containing labelled fence text", "‸```md\n```js\nx\n```", false),
        Case("new fence above a labelled block", "‸```swift\n\npara\n\n```js\nx\n```", afterTypingFence: true, true),
        Case("new fence above a bare block", "‸```swift\n\npara\n\n```\nx\n```", afterTypingFence: true, true),
        Case(
            "new fence above a bare block and a labelled block",
            "‸```swift\n\n```\nx\n```\n\n```js\ny\n```",
            afterTypingFence: true,
            true
        ),
        Case("new fence above a longer labelled block", "‸```swift\n\n````js\nx\n````", afterTypingFence: true, true),
        Case("new fence above a tilde block", "‸```swift\n\n~~~\nx\n~~~", true),
        Case("shorter fences inside a longer block", "‸````markdown\n```js\nx\n```\n````", false),
        Case("backtick fences inside a tilde block", "‸~~~\n```js\nx\n```\n~~~", false),
        Case("unclosed tilde fence", "‸~~~\n```js\nx\n```", true),
        Case("inline-code-like line inside a block", "‸```\nuse ```x``` here\n```", false),
        Case("closing fence of an open block", "```\ncode\n‸```", false),
        Case("line inside an open block", "```swift\n‸```js", false),
        Case("backtick in the info string", "‸```a`b\ncode", false),
        Case("plain text", "‸plain", false),
        Case("fence inside YAML frontmatter", "---\nnote: |\n‸  ```\n---\nbody", false),
        Case("fence after frontmatter", "---\na: 1\n---\n‸```swift", true),
        Case("four spaces of indentation", "‸    ```swift", false),
        Case("list-item fence at the end", "- item\n‸    ```swift", indentation: .anyWhitespace, true),
        Case(
            "list-item fence of a closed block",
            "- item\n‸    ```swift\n    code\n    ```",
            indentation: .anyWhitespace,
            false
        ),
        Case(
            "indented code below a new root fence",
            "‸```\n\n    ```\n\n# tail",
            indentation: .anyWhitespace,
            true
        ),
        Case(
            "indented code below a new root fence while typing",
            "‸```\n\n    ```\n\n# tail",
            indentation: .anyWhitespace,
            afterTypingFence: true,
            true
        ),
        Case("tab-indented code below a new root fence", "‸```\n\n\t```", indentation: .anyWhitespace, true),
        Case(
            "indented labelled code below a new root fence while typing",
            "‸```\n\n    ```js\n\n# tail",
            indentation: .anyWhitespace,
            afterTypingFence: true,
            true
        ),
        Case("closer three columns deep", "‸```\nx\n   ```", indentation: .anyWhitespace, false),
        Case(
            "list-item fence with a deeper fence-like line",
            "- item\n‸  ```\n      ```\n  ```",
            indentation: .anyWhitespace,
            false
        ),
        Case("CRLF fence at the end", "intro\r\n‸```swift\r\n", true),
        Case("CRLF closed block", "intro\r\n‸```swift\r\nx\r\n```", false),
        Case("CR closed block", "intro\r‸```swift\rx\r```", false),
        Case("non-ASCII before a new fence", "上😀\n‸```swift", true),
        Case("non-ASCII in a closed block", "上😀\n‸```swift\n上😀\n```", false),
    ]
}
