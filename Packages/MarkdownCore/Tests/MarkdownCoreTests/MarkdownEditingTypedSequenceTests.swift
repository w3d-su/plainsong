@testable import MarkdownCore
import XCTest

/// Editing helpers driven the way a person reaches them: typing a code fence one backtick
/// at a time, pressing Enter with the caret in front of a list marker, and Italic on text
/// that is already bold.
final class MarkdownEditingTypedSequenceTests: XCTestCase {
    func testTypingThreeBackticksThenEnterBuildsAClosedFence() {
        var document = TypedDocument()
        document.type("`")
        document.type("`")
        document.type("`")
        XCTAssertEqual(document.text, "```")
        XCTAssertEqual(document.selection, NSRange(location: 3, length: 0))

        document.pressEnter()
        XCTAssertEqual(document.text, "```\n\n```")
        XCTAssertEqual(document.selection, NSRange(location: 4, length: 0))
    }

    func testBacktickAfterTwoBackticksIsNotPaired() {
        for text in ["``", "```", "intro\n``", "- item\n    ``"] {
            XCTAssertNil(
                MarkdownEditing.apply(
                    .type("`", fileKind: .markdown),
                    to: text,
                    selection: NSRange(location: (text as NSString).length, length: 0)
                ),
                text
            )
        }
    }

    func testSingleBacktickStillPairsAndWrapsSelections() {
        assertEdit(.type("`", fileKind: .markdown), from: "<caret>", to: "`<caret>`")
        assertEdit(.type("`", fileKind: .markdown), from: "a <caret>", to: "a `<caret>`")
        assertEdit(.type("`", fileKind: .markdown), from: "``[[code]]", to: "```[[code]]`")
    }

    func testEnterBeforeOrInsideAListMarkerIsLeftToTheTextView() {
        for raw in [
            "<caret>- item",
            "-<caret> item",
            "    <caret>- item",
            "<caret>1. one\n2. two",
            "1<caret>. one\n2. two",
            "- [<caret> ] todo",
            "<caret>- ",
        ] {
            let input = MarkedText(raw)
            XCTAssertNil(
                MarkdownEditing.apply(
                    .insertNewline(fileKind: .markdown),
                    to: input.text,
                    selection: input.selection
                ),
                raw
            )
        }
    }

    func testEnterAtTheStartOfListItemContentStillContinuesTheList() {
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- <caret>item",
            to: "- \n- <caret>item"
        )
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "1. <caret>one\n2. two",
            to: "1. \n2. <caret>one\n3. two"
        )
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- [x] <caret>done",
            to: "- [x] \n- [ ] <caret>done"
        )
    }

    func testItalicOnBoldTextAddsItalicInsteadOfReplacingBold() {
        assertEdit(.format(.italic), from: "**[[word]]**", to: "***[[word]]***")
        assertEdit(.format(.italic), from: "[[**word**]]", to: "*[[**word**]]*")
        assertEdit(.format(.italic), from: "a **[[中文]]** b", to: "a ***[[中文]]*** b")
    }

    func testItalicStillTogglesOffItalicAndBoldItalic() {
        assertEdit(.format(.italic), from: "*[[word]]*", to: "[[word]]")
        assertEdit(.format(.italic), from: "[[*word*]]", to: "[[word]]")
        assertEdit(.format(.italic), from: "***[[word]]***", to: "**[[word]]**")
        assertEdit(.format(.italic), from: "[[***word***]]", to: "[[**word**]]")
        assertEdit(.format(.italic), from: "[[**]]", to: "[[]]")
    }

    func testBoldIsUnchangedNextToItalicDelimiters() {
        assertEdit(.format(.bold), from: "*[[word]]*", to: "***[[word]]***")
        assertEdit(.format(.bold), from: "***[[word]]***", to: "*[[word]]*")
        assertEdit(.format(.bold), from: "[[**word**]]", to: "[[word]]")
    }

    private func assertEdit(
        _ command: MarkdownEditCommand,
        from rawInput: String,
        to rawExpected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let input = MarkedText(rawInput)
        let expected = MarkedText(rawExpected)
        guard let edit = MarkdownEditing.apply(command, to: input.text, selection: input.selection) else {
            XCTFail("Expected edit", file: file, line: line)
            return
        }

        let actual = NSMutableString(string: input.text)
        actual.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        XCTAssertEqual(actual as String, expected.text, file: file, line: line)
        XCTAssertEqual(edit.newSelection, expected.selection, file: file, line: line)
    }
}

/// A document edited one key at a time. A key the helpers decline is inserted as typed,
/// which is what the text view does with it.
private struct TypedDocument {
    private(set) var text = ""
    private(set) var selection = NSRange(location: 0, length: 0)

    mutating func type(_ input: String) {
        perform(.type(input, fileKind: .markdown), fallback: input)
    }

    mutating func pressEnter() {
        perform(.insertNewline(fileKind: .markdown), fallback: "\n")
    }

    private mutating func perform(_ command: MarkdownEditCommand, fallback: String) {
        let storage = NSMutableString(string: text)
        if let edit = MarkdownEditing.apply(command, to: text, selection: selection) {
            storage.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
            selection = edit.newSelection
        } else {
            storage.replaceCharacters(in: selection, with: fallback)
            selection = NSRange(location: selection.location + (fallback as NSString).length, length: 0)
        }
        text = storage as String
    }
}

private struct MarkedText {
    let text: String
    let selection: NSRange

    init(_ raw: String) {
        if let start = raw.range(of: "[["), let end = raw.range(of: "]]") {
            var text = raw
            text.removeSubrange(end)
            text.removeSubrange(start)
            self.text = text
            selection = NSRange(
                location: raw[..<start.lowerBound].utf16.count,
                length: raw[start.upperBound ..< end.lowerBound].utf16.count
            )
            return
        }

        guard let caret = raw.range(of: "<caret>") else {
            self.text = raw
            selection = NSRange(location: 0, length: 0)
            return
        }

        var text = raw
        text.removeSubrange(caret)
        self.text = text
        selection = NSRange(location: raw[..<caret.lowerBound].utf16.count, length: 0)
    }
}
