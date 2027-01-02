@testable import MarkdownCore
import XCTest

/// Enter with the caret in front of a list marker, and Italic on text that is already bold.
final class MarkdownEditingMarkerBoundaryTests: XCTestCase {
    func testEnterBeforeOrInsideAListMarkerIsLeftToTheTextView() {
        for raw in [
            "<caret>- item",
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

    func testEnterAtTheEndOfTheMarkerContinuesTheList() {
        assertEdit(.insertNewline(fileKind: .markdown), from: "-<caret> item", to: "-\n- <caret> item")
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "1.<caret> one\n2. two",
            to: "1.\n2. <caret> one\n3. two"
        )
        assertEdit(.insertNewline(fileKind: .markdown), from: "- [ ]<caret> todo", to: "- [ ]\n- [ ] <caret> todo")
    }

    /// A second Enter in the middle of an item: the first one left a space before `two`.
    func testEnterBeforeLeadingSpaceInItemContentContinuesTheList() {
        assertEdit(.insertNewline(fileKind: .markdown), from: "- <caret> two", to: "- \n- <caret> two")
        assertEdit(.insertNewline(fileKind: .markdown), from: "1. <caret> two", to: "1. \n2. <caret> two")
        assertEdit(.insertNewline(fileKind: .markdown), from: "- [ ] <caret> two", to: "- [ ] \n- [ ] <caret> two")
    }

    func testEnterOnAnEmptyItemWithExtraSpacesExitsTheList() {
        for raw in ["- <caret>", "- <caret> ", "-  <caret>", "- [ ]<caret>", "- [ ] <caret> ", "1. <caret>  "] {
            assertEdit(.insertNewline(fileKind: .markdown), from: raw, to: "<caret>")
        }
    }

    func testItalicOnBoldTextAddsItalicInsteadOfReplacingBold() {
        assertEdit(.format(.italic), from: "**[[word]]**", to: "***[[word]]***")
        assertEdit(.format(.italic), from: "*[[*word*]]*", to: "**[[*word*]]**")
        assertEdit(.format(.italic), from: "*[[*word**]]", to: "**[[*word**]]*")
        assertEdit(.format(.italic), from: "[[**word**]]", to: "*[[**word**]]*")
        assertEdit(.format(.italic), from: "a **[[中文]]** b", to: "a ***[[中文]]*** b")
    }

    /// The shorter run decides: `*word**` is an italic word and a literal asterisk, so one
    /// press removes the italic instead of adding asterisks that no later press takes off.
    func testItalicTogglesOffWhenOneSideHasAnExtraAsterisk() {
        assertEdit(.format(.italic), from: "*[[word]]**", to: "[[word]]*")
        assertEdit(.format(.italic), from: "**[[word]]*", to: "*[[word]]")
        assertEdit(.format(.italic), from: "[[*word**]]", to: "[[word*]]")
        assertEdit(.format(.italic), from: "[[**word*]]", to: "[[*word]]")
        assertEdit(.format(.italic), from: "\\**[[word]]*", to: "\\*[[word]]")
    }

    func testItalicTreatsEscapedAsterisksAsText() {
        assertEdit(.format(.italic), from: #"[[*f\*\*\**]]"#, to: #"[[f\*\*\*]]"#)
        assertEdit(.format(.italic), from: #"***[[note\*]]* more**"#, to: #"**[[note\*]] more**"#)
        assertEdit(.format(.italic), from: #"\*[[word]]*"#, to: #"\**[[word]]**"#)
        assertEdit(.format(.italic), from: #"\\*[[word]]*"#, to: #"\\[[word]]"#)
    }

    func testItalicRoundTripsLiteralMultiplicationWithoutJoiningSeparateSpans() {
        assertEdit(.format(.italic), from: "[[2 * 3]]", to: "*[[2 * 3]]*")
        assertEdit(.format(.italic), from: "*[[2 * 3]]*", to: "[[2 * 3]]")
        assertEdit(.format(.italic), from: "[[*2 * 3*]]", to: "[[2 * 3]]")
        assertEdit(.format(.italic), from: "*[[甲　*　乙]]*", to: "[[甲　*　乙]]")
        assertEdit(.format(.italic), from: "[[*a* and *b*]]", to: "*[[*a* and *b*]]*")
    }

    /// A selection can hold spans of the same marker. The second press must still take off what the
    /// first one added, and a pair around a nested span is a pair.
    func testAMarkerSwitchesOffAroundSpansOfTheSameMarker() {
        let roundTrips: [(MarkdownFormattingCommand, [String])] = [
            (.bold, ["[[This is **very** important]]", "**[[This is **very** important]]**"]),
            (.bold, ["[[**a** and **b**]]", "**[[**a** and **b**]]**"]),
            (.bold, ["**[[a** and **b]]**", "[[a** and **b]]"]),
            (.italic, ["[[one *two* three]]", "*[[one *two* three]]*"]),
            (.italic, ["[[*a* and *b*]]", "*[[*a* and *b*]]*"]),
            (.italic, ["[[**a** and *b*]]", "*[[**a** and *b*]]*"]),
            (.italic, ["[[*a* and **b**]]", "*[[*a* and **b**]]*"]),
            (.italic, ["[[**a** and **b**]]", "*[[**a** and **b**]]*"]),
            // The `**` around is bold, so Italic adds to it.
            (.italic, ["**[[*a* and *b*]]**", "***[[*a* and *b*]]***"]),
            (.italic, ["**[[**a** and *b*]]**", "***[[**a** and *b*]]***"]),
            (.strikethrough, ["[[one ~~two~~ three]]", "~~[[one ~~two~~ three]]~~"]),
            (.strikethrough, ["[[~~a~~ and ~~b~~]]", "~~[[~~a~~ and ~~b~~]]~~"]),
            (.inlineCode, ["[[run `ls` now]]", "`[[run `ls` now]]`"]),
            (.inlineCode, ["[[`a` and `b`]]", "`[[`a` and `b`]]`"]),
        ]
        for (command, states) in roundTrips {
            assertEdit(.format(command), from: states[0], to: states[1])
            assertEdit(.format(command), from: states[1], to: states[0])
        }
        assertEdit(.format(.bold), from: "[[**This is **very** important**]]", to: "[[This is **very** important]]")
        assertEdit(.format(.bold), from: "[[**use `**` here**]]", to: "[[use `**` here]]")
        assertEdit(.format(.italic), from: "[[*one *two* three*]]", to: "[[one *two* three]]")
        assertEdit(.format(.italic), from: #"**[[*a* or \*b\*]]**"#, to: #"***[[*a* or \*b\*]]***"#)
    }

    func testItalicOnASelectionOfTwoDifferentPairsKeepsTheBoldPair() {
        assertEdit(.format(.italic), from: "[[*a* and **word**]]", to: "*[[*a* and **word**]]*")
    }

    func testItalicStillTogglesOffItalicAndBoldItalic() {
        assertEdit(.format(.italic), from: "*[[word]]*", to: "[[word]]")
        assertEdit(.format(.italic), from: "[[*word*]]", to: "[[word]]")
        assertEdit(.format(.italic), from: "***[[word]]***", to: "**[[word]]**")
        assertEdit(.format(.italic), from: "**[[*word*]]**", to: "**[[word]]**")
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
