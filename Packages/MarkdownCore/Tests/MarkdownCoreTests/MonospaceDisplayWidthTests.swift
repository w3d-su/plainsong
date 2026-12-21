@testable import MarkdownCore
import XCTest

/// Format Table pads cells by monospace width: wide East Asian text and emoji take two
/// cells, ambiguous punctuation one, and combining marks none.
final class MonospaceDisplayWidthTests: XCTestCase {
    func testCellCounts() {
        let cases: [(String, Int)] = [
            ("abc", 3),
            ("茶", 2), ("한글", 4), ("カタカナ", 8), ("Ａ", 2), ("　", 2), ("𠀋", 2),
            ("’", 1), ("—", 1), ("…", 1), ("→", 1), ("é", 1), ("Việt", 4), ("Ωμέγα", 5),
            ("e\u{301}", 1), ("a\u{20DD}", 1), ("\u{200B}", 0), ("\u{00AD}", 0),
            ("😀", 2), ("🇹🇼", 2), ("👍🏽", 2), ("👨‍👩‍👧", 2), ("❤️", 2), ("❤", 1), ("1️⃣", 2),
        ]
        for (text, cells) in cases {
            XCTAssertEqual(MonospaceDisplayWidth.cells(in: text), cells, text.debugDescription)
        }
    }

    func testFormatTableAlignsAmbiguousPunctuationCombiningMarksAndEmojiSequences() {
        let source = "|A|B|\n|-|-|\n|it’s — ok…|→|\n|Việt|e\u{301}|\n|🇹🇼|👍🏽|"
        let formatted = "| A          | B   |\n| ---------- | --- |\n| it’s — ok… | →   |\n"
            + "| Việt       | e\u{301}   |\n| 🇹🇼         | 👍🏽  |"
        let edit = MarkdownEditing.apply(.formatTable, to: source, selection: NSRange(location: 0, length: 0))
        XCTAssertEqual(edit?.replacementString, formatted)
    }
}
