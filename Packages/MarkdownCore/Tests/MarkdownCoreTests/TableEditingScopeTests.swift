@testable import MarkdownCore
import XCTest

/// Where the table commands act, and what a new row looks like.
final class TableEditingScopeTests: XCTestCase {
    private let table = "| a | b |\n| - | - |\n| 1 | 2 |\n"

    /// An indented code block can show an opening fence that never closes. It opens no fence, so
    /// the tables below it stay tables.
    func testTablesBelowIndentedCodeThatShowsAFenceStayEditable() throws {
        let text = "Example:\n\n    ```\n\n" + table
        let first = (text as NSString).range(of: "| a")
        let tab = try XCTUnwrap(apply(.insertTab(backwards: false), to: text, at: first.location + 2))
        XCTAssertEqual(tab.newSelection, (text as NSString).range(of: "b"))
        XCTAssertNotNil(apply(.formatTable, to: text, at: first.location + 2))
        let end = (text as NSString).length - 1
        XCTAssertEqual(
            apply(.insertNewline(fileKind: .markdown), to: text, at: end)?.replacementString,
            "\n|  |  |"
        )
    }

    func testTablesInsideAFenceAreCode() {
        for opening in ["```\n", "~~~md\n", "- item\n\n  ```\n"] {
            let text = opening + table, caret = (text as NSString).range(of: "| a").location + 2
            XCTAssertNil(apply(.insertTab(backwards: false), to: text, at: caret), opening)
            XCTAssertNil(apply(.formatTable, to: text, at: caret), opening)
        }
    }

    /// A fence belongs to the list item around it at any depth; four columns deeper than the item's
    /// text it is indented code instead.
    func testAFenceDeepInAListIsAFence() {
        for (before, indent, isFence) in [
            ("1. item\n\n", "    ", true), ("- a\n  - b\n\n", "    ", true), ("- item\n\n", "\t", true),
            ("- a\n  - b\n    - c\n\n      text\n\n", "      ", true), ("1. item\nlazy line\n\n", "    ", true),
            ("- item\n\n", "      ", false), ("- a\n  - b\n\n  text of a\n\n", "      ", false),
            ("- item\n\nText.\n\n", "    ", false), ("123456. item\n\n", "    ", false), ("Text\n", "    ", false),
            ("- - -\n\n", "    ", false), ("* * *\n\n", "    ", false), ("- a\n# H\n\n", "    ", false),
            ("- a\n\n  # H\n\n", "    ", true), ("- a\n#tag\n\n", "    ", true), ("- -\n\n", "    ", true),
        ] {
            let rows = ["```md", "| a | b |", "| - | - |", "| 1 | 2 |"].map { indent + $0 }
            let text = before + rows.joined(separator: "\n")
            let row = apply(.insertNewline(fileKind: .markdown), to: text, at: (text as NSString).length)
            XCTAssertEqual(row?.replacementString.contains("|") != true, isFence, text)
        }
        let shown = "    ```\n\n```\n" + table
        XCTAssertNil(apply(.formatTable, to: shown, at: (shown as NSString).range(of: "| a").location + 2))
    }

    /// GFM takes the number of columns from the header and ignores the cells beyond it.
    func testANewRowHasTheColumnsOfTheHeader() {
        let text = "| a | b |\n| - | - |\n| 1 | 2 | 3 |"
        let row = apply(.insertNewline(fileKind: .markdown), to: text, at: (text as NSString).length)
        XCTAssertEqual(row?.replacementString, "\n|  |  |")
    }

    func testTabMovesToTheNextCellWhenTheSelectionLeavesTheTable() throws {
        let text = table + "- item\n", start = (text as NSString).range(of: "1").location
        let selection = NSRange(location: start, length: (text as NSString).length - 1 - start)
        let tab = try XCTUnwrap(MarkdownEditing.apply(.insertTab(backwards: false), to: text, selection: selection))
        XCTAssertEqual(tab.replacementString, "")
        XCTAssertEqual(tab.newSelection, (text as NSString).range(of: "2"))
    }

    private func apply(_ command: MarkdownEditCommand, to text: String, at caret: Int) -> MarkdownEditResult? {
        MarkdownEditing.apply(command, to: text, selection: NSRange(location: caret, length: 0))
    }
}
