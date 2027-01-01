@testable import MarkdownCore
import XCTest

/// Where `:sm` offers emoji: anywhere except straight after an ASCII letter or digit, where the
/// colon belongs to a URL, a time, a `key:` or the end of a finished `:shortcode:`.
final class CompletionEmojiTriggerTests: XCTestCase {
    func testColonAfterPunctuationOrNonASCIITextOffersEmoji() {
        for prefix in ["first|", "你好", "(", "**", "", "Mood ", "- "] {
            let results = completions(from: prefix + ":sm")
            XCTAssertEqual(results.first?.label, ":smile:", prefix)
            let colon = NSRange(location: prefix.utf16.count, length: 3)
            XCTAssertEqual(results.first?.replacementRange, colon, prefix)
        }
    }

    func testColonAfterAnASCIILetterOrDigitStaysQuiet() {
        for text in ["https://example.com:sm", "foo:sm", "12:30", ":smile:", ":smile:sm", "first|foo:sm"] {
            XCTAssertTrue(completions(from: text).isEmpty, text)
        }
    }

    func testOneCharacterFrontmatterValuesAndFencedCodeStayQuiet() {
        for text in ["first|:s", "你好:s", "(:", "---\ntitle: (:sm", "```md\nfirst|:sm", "```js (:sm"] {
            let closing = text.hasPrefix("---") ? "\n---\n" : ""
            XCTAssertTrue(completions(from: text, before: closing).isEmpty, text)
        }
    }

    func testIndentationBeforeAFenceMarkerIsNotInsideTheFence() {
        XCTAssertFalse(completions(from: "text\n\n ", before: " ```js\ncode\n```\n").isEmpty)
        XCTAssertTrue(completions(from: "text\n\n```js\n ", before: "code\n```\n").isEmpty)
    }

    private func completions(from text: String, before suffix: String = "") -> [Completion] {
        CompletionEngine().complete(text: text + suffix, cursor: text.utf16.count, workspace: .empty)
    }
}
