import Foundation
@testable import MarkdownCore
import XCTest

/// A selection that covers a heading prefix shrinks with the prefix and stays inside the text.
final class HeadingToggleSelectionTests: XCTestCase {
    private func edit(
        _ command: MarkdownEditCommand,
        _ text: String,
        _ selection: NSRange,
        fileKind: FileKind = .markdown
    ) throws -> (text: String, selection: NSRange) {
        let edit = try XCTUnwrap(MarkdownEditing.apply(command, to: text, selection: selection, fileKind: fileKind))
        let result = NSMutableString(string: text)
        result.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        return (result as String, edit.newSelection)
    }

    func testParagraphCommandKeepsAWholeLineSelectionOnTheLine() throws {
        let result = try edit(.format(.paragraph), "### Title", NSRange(location: 0, length: 9))
        XCTAssertEqual(result.text, "Title")
        XCTAssertEqual(result.selection, NSRange(location: 0, length: 5))
    }

    func testTogglingTheSameLevelOffKeepsTheSelectionOnTheLine() throws {
        let result = try edit(.format(.heading(level: 3)), "old\n### Title\nnext", NSRange(location: 4, length: 9))
        XCTAssertEqual(result.text, "old\nTitle\nnext")
        XCTAssertEqual(result.selection, NSRange(location: 4, length: 5))
    }

    func testHashesWithoutAFollowingSpaceArePlainText() throws {
        for text in ["#", "   ###", "###title", "####### Title"] {
            let caret = NSRange(location: text.utf16.count, length: 0)
            XCTAssertNil(MarkdownEditing.apply(.format(.paragraph), to: text, selection: caret), text)
            let result = try edit(.format(.heading(level: 2)), text, caret)
            XCTAssertEqual(result.text, text.hasPrefix("   ") ? "   ## ###" : "## " + text)
            XCTAssertEqual(result.selection, NSRange(location: caret.location + 3, length: 0))
        }
    }

    func testSeveralLinesLeaveCodeMathAndFrontmatterAlone() throws {
        for block in [
            "```sh\n# install\n```", "- ~~~\n  # install\n  ~~~", "> ```\n> # install\n> ```", "$$\n# x\n$$",
            "text:\n\n    # install",
        ] {
            let heading = "## One\n\n\(block)\n\ntwo", whole = NSRange(location: 0, length: heading.utf16.count)
            let text = block.hasPrefix("text") ? block.replacingOccurrences(of: "text", with: "# text") : block
            XCTAssertEqual(try edit(.format(.paragraph), heading, whole).text, "One\n\n\(block)\n\ntwo")
            XCTAssertEqual(try edit(.format(.heading(level: 1)), heading, whole).text, "# One\n\n\(text)\n\n# two")
        }
        // A heading outside the code still decides whether the command switches off.
        let marked = "# One\n```\nls\n```\n# Two"
        XCTAssertEqual(
            try edit(.format(.heading(level: 1)), marked, NSRange(location: 0, length: marked.utf16.count)).text,
            "One\n```\nls\n```\nTwo"
        )
        let commented = "---\n# comment\ntitle: x\n---\n\u{FEFF}text", code = "```\n# a\n# b\n```"
        XCTAssertEqual(
            try edit(.format(.heading(level: 1)), commented, NSRange(location: 0, length: commented.utf16.count)).text,
            "---\n# comment\ntitle: x\n---\n# \u{FEFF}text"
        )
        for command in [MarkdownFormattingCommand.paragraph, .heading(level: 1)] {
            let inside = NSRange(location: 4, length: 7)
            XCTAssertNil(MarkdownEditing.apply(.format(command), to: code, selection: inside))
        }
    }

    /// The fence needs no blank line above it, and a second press finds no `#` four columns in.
    func testSeveralLinesLeaveTheIndentedLinesOfAFootnoteDefinitionAlone() throws {
        let fence = "\n    ```sh\n    # install\n    ```\n"
        for body in [" Run\(fence)", "\n\(fence)\n    # Then\n", " - Run\n  \(fence)    Then\n\n"] {
            let note = "a\n\n[^1]:\(body)text\n\nend", whole = NSRange(location: 0, length: note.utf16.count)
            let marked = try edit(.format(.heading(level: 1)), note, whole)
            XCTAssertEqual(marked.text, "# a\n\n# [^1]:\(body)# text\n\n# end")
            XCTAssertEqual(try edit(.format(.heading(level: 1)), marked.text, marked.selection).text, note)
        }
    }

    /// Nested items and continuation lines. A second press would not find a `#` four columns in.
    func testSeveralLinesLeaveLinesFourColumnsInAlone() throws {
        for kind in [FileKind.markdown, .mdx] {
            for (text, marked) in [
                ("- a\n    - b\n\ntext", "## - a\n    - b\n\n## text"),
                ("1. one\n\tmore\n  \tand more", "## 1. one\n\tmore\n  \tand more"),
                ("[^1]: Note\n    more\n\nend", "## [^1]: Note\n    more\n\n## end"),
                ("- a\n   - b", "## - a\n   ## - b"),
            ] {
                let whole = NSRange(location: 0, length: text.utf16.count)
                let first = try edit(.format(.heading(level: 2)), text, whole, fileKind: kind)
                XCTAssertEqual(first.text, marked)
                let second = try edit(.format(.heading(level: 2)), first.text, first.selection, fileKind: kind)
                XCTAssertEqual(second.text, text)
            }
        }
    }

    func testCaretInsideAReplacedPrefixMovesToItsEnd() throws {
        let result = try edit(.format(.heading(level: 1)), "### Title", NSRange(location: 1, length: 0))
        XCTAssertEqual(result.text, "# Title")
        XCTAssertEqual(result.selection, NSRange(location: 2, length: 0))
    }
}
