@testable import MarkdownCore
import XCTest

/// The Code Fence command next to other text and in CRLF documents, and the list and table
/// Enter helpers on lines inside fenced code. `[[` and `]]` mark the selection, `<caret>` a
/// caret.
final class MarkdownEditingCodeFenceTests: XCTestCase {
    func testCodeFenceCommandPutsEachFenceOnItsOwnLine() {
        assertEdit(.format(.codeFence), from: "text <caret>", to: "text \n```\n<caret>\n```")
        assertEdit(.format(.codeFence), from: "<caret>text", to: "```\n<caret>\n```\ntext")
        assertEdit(.format(.codeFence), from: "te<caret>xt", to: "te\n```\n<caret>\n```\nxt")
        assertEdit(.format(.codeFence), from: "foo [[bar]] baz", to: "foo \n```\n[[bar]]\n```\n baz")
        assertEdit(.format(.codeFence), from: "a\n<caret>\nb", to: "a\n```\n<caret>\n```\nb")
    }

    func testCodeFenceCommandClosesOnTheLineAfterASelectionEndingWithALineBreak() {
        assertEdit(.format(.codeFence), from: "[[one\n]]two", to: "```\n[[one\n]]```\ntwo")
        assertEdit(.format(.codeFence), from: "[[one\r\n]]two", to: "```\r\n[[one\r\n]]```\r\ntwo")
    }

    func testCodeFenceCommandKeepsABlankLineOrFinalLineBreakAfterTheSelection() {
        assertEdit(.format(.codeFence), from: "[[one\n]]\ntwo", to: "```\n[[one\n]]```\n\ntwo")
        assertEdit(.format(.codeFence), from: "[[one\n]]", to: "```\n[[one\n]]```\n")
        assertEdit(.format(.codeFence), from: "zero\n[[one\n]]\n", to: "zero\n```\n[[one\n]]```\n\n")
        assertEdit(.format(.codeFence), from: "[[one\r\n]]\r\ntwo", to: "```\r\n[[one\r\n]]```\r\n\r\ntwo")
        assertEdit(.format(.codeFence), from: "[[one\r]]", to: "```\r[[one\r]]```\r")
    }

    func testCodeFenceCommandUsesTheDocumentsLineEndings() {
        assertEdit(.format(.codeFence), from: "a\r\n[[b]]", to: "a\r\n```\r\n[[b]]\r\n```")
        assertEdit(.format(.codeFence), from: "a\r\n<caret>", to: "a\r\n```\r\n<caret>\r\n```")
        assertEdit(.format(.codeFence), from: "a\r[[b]]\rc", to: "a\r```\r[[b]]\r```\rc")
        assertEdit(.format(.codeFence), from: "[[```\r\nb\r\n```]]", to: "[[b]]")
        assertEdit(.format(.codeFence), from: "[[```\r\n\r\n```]]", to: "[[]]")
    }

    func testListEnterInsideFencedCodeIsAPlainNewline() {
        let enter = MarkdownEditCommand.insertNewline(fileKind: .markdown)
        for text in [
            "```diff\n- old<caret>\n+ new\n```",
            "```diff\n- old\n+ new<caret>\n```",
            "~~~\n1. step<caret>\n~~~",
            "```\n- <caret>\n```",
            "```\n- [ ] task<caret>",
            "- item\n    ```\n    - code<caret>\n    ```",
        ] {
            XCTAssertNil(edit(enter, in: text), text)
        }

        assertEdit(enter, from: "```\ncode\n```\n- item<caret>", to: "```\ncode\n```\n- item\n- <caret>")
        assertEdit(enter, from: "```\ncode\n```\n- <caret>", to: "```\ncode\n```\n<caret>")
        assertEdit(enter, from: "~~~\n- a\n~~~\n- b<caret>", to: "~~~\n- a\n~~~\n- b\n- <caret>")
    }

    func testTableEnterInsideFencedCodeIsAPlainNewline() {
        let enter = MarkdownEditCommand.insertNewline(fileKind: .markdown)
        XCTAssertNil(edit(enter, in: "```md\n| a | b |\n| - | - |\n| c | d |<caret>\n```"))
        XCTAssertNil(edit(enter, in: "```md\n| a | b |<caret>\n| - | - |\n```"))

        assertEdit(
            enter,
            from: "```\ncode\n```\n| a | b |\n| - | - |\n| c | d |<caret>",
            to: "```\ncode\n```\n| a | b |\n| - | - |\n| c | d |\n| [[ ]]|  |"
        )
    }

    private func assertEdit(
        _ command: MarkdownEditCommand,
        from rawInput: String,
        to rawExpected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let input = Marked(rawInput)
        let expected = Marked(rawExpected)
        guard let edit = MarkdownEditing.apply(command, to: input.text, selection: input.selection) else {
            return XCTFail("Expected an edit for \(rawInput.debugDescription)", file: file, line: line)
        }
        let result = NSMutableString(string: input.text)
        result.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        XCTAssertEqual(result as String, expected.text, file: file, line: line)
        XCTAssertEqual(edit.newSelection, expected.selection, file: file, line: line)
    }

    private func edit(_ command: MarkdownEditCommand, in rawInput: String) -> MarkdownEditResult? {
        let input = Marked(rawInput)
        return MarkdownEditing.apply(command, to: input.text, selection: input.selection)
    }
}

/// Text with a `[[selection]]` or a `<caret>`.
private struct Marked {
    let text: String
    let selection: NSRange

    init(_ raw: String) {
        if let start = raw.range(of: "[["), let end = raw.range(of: "]]") {
            let location = raw[..<start.lowerBound].utf16.count
            let length = raw[start.upperBound ..< end.lowerBound].utf16.count
            text = String(raw[..<start.lowerBound]) + raw[start.upperBound ..< end.lowerBound] + raw[end.upperBound...]
            selection = NSRange(location: location, length: length)
        } else if let caret = raw.range(of: "<caret>") {
            text = String(raw[..<caret.lowerBound]) + raw[caret.upperBound...]
            selection = NSRange(location: raw[..<caret.lowerBound].utf16.count, length: 0)
        } else {
            text = raw
            selection = NSRange(location: 0, length: 0)
        }
    }
}
