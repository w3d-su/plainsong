@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import XCTest

/// Mac check of the audit's B1 fix: the third backtick opened the language list, so Enter
/// accepted its first language instead of reaching the code fence helper.
@MainActor
final class CompletionFenceTriggerTests: XCTestCase {
    func testFenceLanguageListWaitsForTheFirstInfoCharacter() {
        func triggers(_ typed: String, after linePrefix: String?) -> Bool {
            EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: typed,
                emojiShortcodePrefixBeforeChange: nil,
                linePrefixBeforeChange: linePrefix,
                fileKind: .markdown
            )
        }

        XCTAssertFalse(triggers("`", after: "``"))
        XCTAssertFalse(triggers("`", after: "```"))
        XCTAssertFalse(triggers("~", after: "~~"))
        XCTAssertTrue(triggers("s", after: "```"))
        XCTAssertTrue(triggers("w", after: "```s"))
        XCTAssertTrue(triggers("p", after: "  ~~~"))
        XCTAssertTrue(triggers("+", after: "```c"))
        XCTAssertFalse(triggers(" ", after: "```js"))
        XCTAssertFalse(triggers("t", after: "```js "))
        XCTAssertFalse(triggers("s", after: "text ```"))
        XCTAssertFalse(triggers("s", after: "``"))
        XCTAssertFalse(triggers("s", after: nil))
    }

    func testNonInfoCharactersSkipReadingTheLinePrefix() {
        func unexpectedPrefix() -> String? {
            XCTFail("Should not read the line prefix")
            return nil
        }
        for key in [" ", "\t", "\n", "\r", "\u{2028}", "`", "~"] {
            XCTAssertFalse(EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: key,
                emojiShortcodePrefixBeforeChange: nil,
                linePrefixBeforeChange: unexpectedPrefix(),
                fileKind: .markdown
            ))
        }
    }

    func testLinePrefixBeforeSelectionStopsAtLineStartAndStaysBounded() {
        let textView = STTextView(frame: .zero)
        textView.text = "intro\r\n  ```sw"
        textView.textSelection = NSRange(location: (textView.text ?? "").utf16.count, length: 0)
        XCTAssertEqual(EditorCompletionSupport.linePrefixBeforeSelection(in: textView), "  ```sw")

        textView.text = "```"
        textView.textSelection = NSRange(location: 3, length: 0)
        XCTAssertEqual(EditorCompletionSupport.linePrefixBeforeSelection(in: textView), "```")

        let longest = String(repeating: "x", count: 64)
        textView.text = "a\n" + longest
        textView.textSelection = NSRange(location: (textView.text ?? "").utf16.count, length: 0)
        XCTAssertEqual(EditorCompletionSupport.linePrefixBeforeSelection(in: textView, limit: 64), longest)

        textView.text = longest + "x"
        textView.textSelection = NSRange(location: (textView.text ?? "").utf16.count, length: 0)
        XCTAssertNil(EditorCompletionSupport.linePrefixBeforeSelection(in: textView, limit: 64))
    }
}
