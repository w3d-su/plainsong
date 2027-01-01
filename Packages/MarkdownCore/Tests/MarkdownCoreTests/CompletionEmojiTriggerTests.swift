@testable import MarkdownCore
import XCTest

/// `:sm` offers emoji after punctuation and after text that is not ASCII, not only after a space.
final class CompletionEmojiTriggerTests: XCTestCase {
    func testColonAfterPunctuationOrNonASCIITextOffersEmoji() {
        for prefix in ["first|", "你好", "(", "**", "", "Mood ", "- "] {
            let text = prefix + ":sm"
            let results = CompletionEngine().complete(text: text, cursor: text.utf16.count, workspace: .empty)
            XCTAssertEqual(results.first?.label, ":smile:", prefix)
            let colon = NSRange(location: prefix.utf16.count, length: 3)
            XCTAssertEqual(results.first?.replacementRange, colon, prefix)
        }
    }
}
