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

    /// The manual check of #344: ```sw, Enter on `swift` in the language list, then a
    /// second Enter. The list's Enter replaces the query; the second reaches the helper.
    func testAcceptingAFenceLanguageThenEnterBuildsAClosedFence() {
        var document = TypedDocument()
        for key in ["`", "`", "`", "s", "w"] {
            document.type(key)
        }
        XCTAssertEqual(document.text, "```sw")

        let languages = CompletionEngine().complete(
            text: document.text,
            cursor: document.selection.location,
            workspace: CompletionWorkspace()
        )
        guard let swift = languages.first(where: { $0.label == "swift" }) else {
            XCTFail("Expected swift in \(languages.map(\.label))")
            return
        }
        document.accept(swift)
        XCTAssertEqual(document.text, "```swift")

        document.pressEnter()
        XCTAssertEqual(document.text, "```swift\n\n```")
        XCTAssertEqual(document.selection, NSRange(location: 9, length: 0))
    }

    func testInvalidReplacementClearsTypedFence() {
        var opener = TypedFenceOpener()
        let caret = NSRange(location: 3, length: 0)
        opener.trackReplacement(in: NSRange(location: 2, length: 0), with: "`", storage: "``")
        XCTAssertTrue(opener.ends(at: caret))
        opener.trackReplacement(in: NSRange(location: NSNotFound, length: 1), with: "s", storage: nil)
        XCTAssertFalse(opener.ends(at: caret))
    }

    func testEnterAfterALabelledOpeningFenceClosesIt() {
        assertEdit(.insertNewline(fileKind: .markdown), from: "```swift<caret>", to: "```swift\n<caret>\n```")
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "``` swift title=\"a.swift\"  <caret>",
            to: "``` swift title=\"a.swift\"  \n<caret>\n```"
        )
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- item\n    ```swift<caret>",
            to: "- item\n    ```swift\n    <caret>\n    ```"
        )
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "intro\r\n```swift<caret>",
            to: "intro\r\n```swift\r\n<caret>\r\n```"
        )
    }

    func testEnterAfterANewOpeningFenceAboveExistingBlocksClosesIt() {
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "```swift<caret>\n\n```js\nx\n```",
            to: "```swift\n<caret>\n```\n\n```js\nx\n```",
            afterTypingFence: true
        )
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "```<caret>\n\n```\nx\n```",
            to: "```\n<caret>\n```\n\n```\nx\n```",
            afterTypingFence: true
        )
    }

    /// Review of #344: four spaces and three backticks below a new root-level fence are
    /// that fence's content, not its closer, so Enter still adds the closing fence and the
    /// heading below stays out of the code block.
    func testEnterAfterANewFenceAboveIndentedCodeClosesIt() {
        for afterTypingFence in [false, true] {
            assertEdit(
                .insertNewline(fileKind: .markdown),
                from: "```<caret>\n\n    ```\n\n# tail",
                to: "```\n<caret>\n```\n\n    ```\n\n# tail",
                afterTypingFence: afterTypingFence
            )
            assertEdit(
                .insertNewline(fileKind: .markdown),
                from: "```swift<caret>\n\n\t```\n\n# tail",
                to: "```swift\n<caret>\n```\n\n\t```\n\n# tail",
                afterTypingFence: afterTypingFence
            )
        }
    }

    func testEnterOnTheOpeningLineOfAClosedBlockIsLeftToTheTextView() {
        for raw in [
            "```swift<caret>\nlet a = 1\n```",
            "```<caret>\nlet a = 1\n```",
            "```swift<caret>\nlet a = 1\n```\n\n```js\nx\n```",
            "```swift<caret>\nlet a = 1\n```\n\n```js\nx",
            "```<caret>\nlet a = 1\n```\n\n```\nx",
            "```swift<caret>\nlet a = 1\n```\n\n~~~js\nx",
            "```<caret>\nlet a = 1\n   ```",
            "- item\n  ```<caret>\n      ```\n  ```",
            "```sw<caret>ift",
            "```a`b<caret>",
            "````<caret>",
            "````swift<caret>",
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
        assertEdit(.format(.italic), from: "*[[*word*]]*", to: "**[[*word*]]**")
        assertEdit(.format(.italic), from: "*[[*word**]]", to: "**[[*word**]]*")
        assertEdit(.format(.italic), from: "[[**word**]]", to: "*[[**word**]]*")
        assertEdit(.format(.italic), from: "a **[[中文]]** b", to: "a ***[[中文]]*** b")
    }

    func testItalicNeverTakesHalfOfAnAsymmetricBoldRun() {
        assertEdit(.format(.italic), from: "[[*word**]]", to: "*[[*word**]]*")
        assertEdit(.format(.italic), from: "[[**word*]]", to: "*[[**word*]]*")
        assertEdit(.format(.italic), from: "*[[word]]**", to: "**[[word]]***")
        assertEdit(.format(.italic), from: "**[[word]]*", to: "***[[word]]**")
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
        afterTypingFence: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let input = MarkedText(rawInput)
        let expected = MarkedText(rawExpected)
        guard let edit = MarkdownEditing.apply(
            command, to: input.text, selection: input.selection, afterTypingFence: afterTypingFence
        ) else {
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

    /// What the editor does when the completion list takes Enter on `completion`.
    mutating func accept(_ completion: Completion) {
        let storage = NSMutableString(string: text)
        storage.replaceCharacters(in: completion.replacementRange, with: completion.insertText)
        selection = NSRange(
            location: completion.replacementRange.location + (completion.insertText as NSString).length,
            length: 0
        )
        text = storage as String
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
