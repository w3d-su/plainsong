@testable import MarkdownCore
import XCTest

final class MarkdownEditCommandTests: XCTestCase {
    func testPlainTypingAndPastedFragmentsStayNative() {
        for kind in [FileKind.markdown, .mdx] {
            for text in ["a", "中", "😀", "", "[]", "<div", "\r\n"] {
                XCTAssertNil(MarkdownEditCommand(typedText: text, fileKind: kind))
            }
        }
    }

    func testTypedCommandMappingAcrossNativeEditors() {
        for kind in [FileKind.markdown, .mdx] {
            for newline in ["\n", "\r", "\u{2028}", "\u{2029}"] {
                XCTAssertEqual(MarkdownEditCommand(typedText: newline, fileKind: kind), .insertNewline(fileKind: kind))
            }
            XCTAssertEqual(MarkdownEditCommand(typedText: "\t", fileKind: kind), .insertTab(backwards: false))
            XCTAssertEqual(MarkdownEditCommand(typedText: "\u{19}", fileKind: kind), .insertTab(backwards: true))
            for input in ["*", "_", "`", "(", "[", "{", "\"", ")", "]", "}"] {
                XCTAssertEqual(MarkdownEditCommand(typedText: input, fileKind: kind), .type(input, fileKind: kind))
            }
            for angle in ["<", ">"] {
                XCTAssertEqual(MarkdownEditCommand(typedText: angle, fileKind: kind),
                               kind == .mdx ? .type(angle, fileKind: kind) : nil)
            }
        }
    }
}

final class PreviewCheckboxRangeTests: XCTestCase {
    func testPreviewCheckboxRangeCountsOnlyMarkdownLineEndings() throws {
        let text = "😀\u{2028}a\u{2029}b\u{0085}c\u{000B}d\u{000C}e\r\n> > 1. [X] task\r>- [ ] next\nplain - [x]"
        for (line, expected) in [(2, "X"), (3, " ")] {
            let marker = try XCTUnwrap(MarkdownEditing.previewCheckboxStateRange(in: text, line: line))
            XCTAssertEqual(String(text[marker]), expected)
        }
        for line in [-1, 0, 1, 4, 5] {
            XCTAssertNil(MarkdownEditing.previewCheckboxStateRange(in: text, line: line))
        }
    }
}

final class MarkdownEditingTests: XCTestCase {
    func testListContinuationBehaviors() {
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- 中文 item<caret>",
            to: "- 中文 item\n- <caret>"
        )

        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "1. one<caret>\n2. two\n3. three",
            to: "1. one\n2. <caret>\n3. two\n4. three"
        )

        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "1. [ ] one<caret>\n2. [x] two",
            to: "1. [ ] one\n2. [ ] <caret>\n3. [x] two"
        )

        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- [ ] todo<caret>",
            to: "- [ ] todo\n- [ ] <caret>"
        )

        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- done\n- <caret>",
            to: "- done\n<caret>"
        )

        assertEdit(
            .insertTab(backwards: false),
            from: "- item<caret>",
            to: "    - item<caret>"
        )

        assertEdit(
            .insertTab(backwards: true),
            from: "    - item<caret>",
            to: "- item<caret>"
        )

        assertEdit(
            .insertTab(backwards: false),
            from: "[[- one\n- two]]\nparagraph",
            to: "[[    - one\n    - two]]\nparagraph"
        )

        assertEdit(
            .insertTab(backwards: true),
            from: "[[    - one\n    - two]]\nparagraph",
            to: "[[- one\n- two]]\nparagraph"
        )
    }

    func testAutoPairingBehaviors() {
        assertEdit(
            .type("*", fileKind: .markdown),
            from: "[[中文]]",
            to: "*[[中文]]*"
        )

        XCTAssertNil(MarkdownEditing.apply(
            .type("*", fileKind: .markdown),
            to: "",
            selection: NSRange(location: 0, length: 0)
        ))

        assertEdit(
            .type("(", fileKind: .markdown),
            from: "hello <caret>",
            to: "hello (<caret>)"
        )

        assertEdit(
            .type(")", fileKind: .markdown),
            from: "(<caret>)",
            to: "()<caret>"
        )

        assertEdit(
            .type("`", fileKind: .markdown),
            from: "[[code]]",
            to: "`[[code]]`"
        )

        assertEdit(
            .type("<", fileKind: .mdx),
            from: "<caret>",
            to: "<<caret>>"
        )

        XCTAssertNil(MarkdownEditing.apply(
            .type("<", fileKind: .markdown),
            to: "",
            selection: NSRange(location: 0, length: 0)
        ))
    }

    func testCodeFenceHelperInsertsClosingFence() {
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "```<caret>",
            to: "```\n<caret>\n```"
        )
    }

    func testCodeFenceHelperDoesNotInsertFenceFromClosingFence() {
        let input = MarkedText("```swift\nprint(\"hi\")\n```<caret>")

        XCTAssertNil(MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: input.text,
            selection: input.selection
        ))
    }

    func testCodeFenceHelperSkipsBackticksInsideTildeFence() {
        let input = MarkedText("~~~markdown\n```<caret>")

        XCTAssertNil(MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: input.text,
            selection: input.selection
        ))
    }

    func testCodeFenceHelperTreatsFenceWithInfoStringAsNonClosing() {
        // "```js" cannot close the "```swift" block, so the typed "```" closes it.
        let input = MarkedText("```swift\nlet a = 1\n```js\n```<caret>")

        XCTAssertNil(MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: input.text,
            selection: input.selection
        ))
    }

    func testCodeFenceHelperRecognizesListItemFences() {
        let closing = MarkedText("- item\n    ```swift\n    code\n    ```<caret>")
        XCTAssertNil(MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: closing.text,
            selection: closing.selection
        ))

        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "- item\n    ```swift\n    code\n    ```\n    ```<caret>",
            to: "- item\n    ```swift\n    code\n    ```\n    ```\n    <caret>\n    ```"
        )
    }

    func testCodeFenceHelperReadsBridgedTextStorageStrings() {
        let input = MarkedText("```swift\n上😀\n```<caret>")
        let bridged = NSMutableString(string: input.text) as String

        XCTAssertNil(MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: bridged,
            selection: input.selection
        ))
    }

    func testCheckboxToggleBehaviors() {
        assertEdit(
            .toggleCheckbox,
            from: "- [ ] one<caret>",
            to: "- [x] one<caret>"
        )

        assertEdit(
            .toggleCheckbox,
            from: "- [ ] one\n[[- [x] two\n- [ ] 三]]",
            to: "- [ ] one\n[[- [ ] two\n- [x] 三]]"
        )

        assertEdit(
            .toggleCheckbox,
            from: "<caret>- item",
            to: "<caret>- [ ] item"
        )
    }

    func testCheckboxTogglePreservesCRLFLineEndings() {
        assertEdit(
            .toggleCheckbox,
            from: "[[  \r\nplain]]",
            to: "[[- [ ] \r\n- [ ] plain]]"
        )
    }

    @MainActor
    func testLineSelectionsIncludeLastLineWhenSelectionEndsAtLineStart() {
        struct TestCase {
            let name: String
            let command: MarkdownEditCommand
            let input: String
            let expected: String
        }

        let testCases: [TestCase] = [
            .init(
                name: "checkbox",
                command: .toggleCheckbox,
                input: "[[a\nb]]",
                expected: "[[- [ ] a\n- [ ] b]]"
            ),
            .init(
                name: "quote",
                command: .format(.quote),
                input: "[[a\nb]]",
                expected: "[[> a\n> b]]"
            ),
        ]

        for testCase in testCases {
            XCTContext.runActivity(named: testCase.name) { _ in
                assertEdit(testCase.command, from: testCase.input, to: testCase.expected)
            }
        }
    }

    func testBlockListTabPreservesCRLFLineEndings() {
        assertEdit(
            .insertTab(backwards: false),
            from: "[[- one\r\n- two]]\r\nparagraph",
            to: "[[    - one\r\n    - two]]\r\nparagraph"
        )
    }

    func testTableEdgeSelectionIntoParagraphIsPreservedWhenNoListCanIndent() {
        for backwards in [false, true] {
            let input = backwards ? "[[a|b\n---|---\nx|y\nparagraph]]" : "a|b\n---|---\nx|[[y\nparagraph]]"
            assertEdit(.insertTab(backwards: backwards), from: input, to: input)
        }
    }

    func testTableEdgeKeysStillIndentAndOutdentOverlappingLists() {
        assertEdit(
            .insertTab(backwards: false),
            from: "a|b\n---|---\nx|[[y\n- one\n- two]]",
            to: "a|b\n---|---\n[[x|y\n    - one\n    - two]]"
        )
        assertEdit(
            .insertTab(backwards: true),
            from: "[[a|b\n---|---\nx|y\n    - one\n    - two]]",
            to: "[[a|b\n---|---\nx|y\n- one\n- two]]"
        )
    }

    func testTableBehaviors() {
        assertEdit(
            .formatTable,
            from: "|Name|Qty|\n|---|---:|\n|茶|2|\n|Longer|10|",
            to: "| Name   | Qty |\n| ------ | --: |\n| 茶     | 2   |\n| Longer | 10  |"
        )

        assertEdit(
            .insertTab(backwards: false),
            from: "| A | B |\n| --- | --- |\n| one<caret>| two |\n      ",
            to: "| A | B |\n| --- | --- |\n| one| [[two]] |\n      "
        )

        assertEdit(
            .insertTab(backwards: true),
            from: "| A | B |\n| --- | --- |\n| one | [[two]] |\n       ",
            to: "| A | B |\n| --- | --- |\n| [[one]] | two |\n       "
        )

        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "| A | B |\n| --- | --- |\n| one | two |<caret>",
            to: "| A | B |\n| --- | --- |\n| one | two |\n| [[ ]]|  |"
        )
    }

    func testTableFormattingPreservesOptionalOuterPipes() {
        for (leading, trailing) in [("|", "|"), ("|", ""), ("", "|"), ("", "")] {
            assertEdit(
                .formatTable,
                from: "\(leading)A|B|C\(trailing)\n\(leading)---|:---|---:\(trailing)\n\(leading)one|two|三😀\(trailing)",
                to: "| A   | B   | C    |\n| --- | :-- | ---: |\n| one | two | 三😀 |"
            )
        }
        assertEdit(
            .formatTable,
            from: "  A|B  \n---|---\n  one|two  ",
            to: "| A   | B   |\n| --- | --- |\n| one | two |"
        )
        assertEdit(
            .formatTable,
            from: #"| A\|B | C"# + "\n| --- | ---\n| one | two",
            to: #"| A\|B | C   |"# + "\n| ---- | --- |\n| one  | two |"
        )
    }

    func testTableNavigationIncludesCellsWithoutOuterPipes() {
        assertEdit(
            .insertTab(backwards: false),
            from: "A|B|C\n---|---|---\none|two<caret>|三😀",
            to: "A|B|C\n---|---|---\none|two|[[三😀]]"
        )
        assertEdit(
            .insertTab(backwards: true),
            from: "A|B|C\n---|---|---\none|[[two]]|三😀",
            to: "A|B|C\n---|---|---\n[[one]]|two|三😀"
        )
        assertEdit(
            .insertNewline(fileKind: .markdown),
            from: "A|B|C\n---|---|---\none|two|三😀<caret>",
            to: "A|B|C\n---|---|---\none|two|三😀\n| [[ ]]|  |  |"
        )
    }

    func testFormattingCommands() {
        assertEdit(
            .format(.bold),
            from: "[[中文]]",
            to: "**[[中文]]**"
        )

        assertEdit(
            .format(.bold),
            from: "**[[中文]]**",
            to: "[[中文]]"
        )

        assertEdit(
            .format(.italic),
            from: "<caret>",
            to: "*<caret>*"
        )

        assertEdit(
            .format(.link),
            from: "[[Plainsong]]",
            to: "[Plainsong](<caret>)"
        )

        assertEdit(
            .format(.heading(level: 2)),
            from: "old\nTitle<caret>",
            to: "old\n## Title<caret>"
        )

        assertEdit(
            .format(.heading(level: 2)),
            from: "## Title<caret>",
            to: "Title<caret>"
        )

        assertEdit(
            .format(.paragraph),
            from: "### Title<caret>",
            to: "Title<caret>"
        )

        assertEdit(
            .format(.quote),
            from: "Quote me<caret>",
            to: "> Quote me<caret>"
        )

        assertEdit(
            .format(.quote),
            from: "> Quote me<caret>",
            to: "Quote me<caret>"
        )
    }

    func testQuoteTogglePreservesCRLFLineEndings() {
        assertEdit(
            .format(.quote),
            from: "[[one\r\ntwo]]",
            to: "[[> one\r\n> two]]"
        )
    }

    func testCodeFenceFormattingCommand() {
        assertEdit(
            .format(.codeFence),
            from: "[[print(\"hi\")]]",
            to: "```\n[[print(\"hi\")]]\n```"
        )

        assertEdit(
            .format(.codeFence),
            from: "[[```\n```]]",
            to: "```\n[[```\n```]]\n```"
        )
    }

    func testIMEGuardDecision() {
        XCTAssertFalse(MarkdownEditing.shouldHandleBehavior(hasMarkedText: true))
        XCTAssertTrue(MarkdownEditing.shouldHandleBehavior(hasMarkedText: false))
    }
}

extension MarkdownEditingTests {
    func testBug09Bug11Bug12Bug15AndBug18EditingRegressions() {
        // BUG-09: unquoting `> ` with caret at start of line 2 must not jump onto line 1.
        assertEdit(.format(.quote), from: "line1\n<caret>> quoted", to: "line1\n<caret>quoted")
        // BUG-09: multi-span selection `**a** and **b**` wraps rather than unwrapping into malformed text.
        assertEdit(.format(.bold), from: "[[**a** and **b**]]", to: "**[[**a** and **b**]]**")
        // BUG-09: italic toggle on `**bold**` wraps instead of turning bold into `*bold*`.
        assertEdit(.format(.italic), from: "**[[bold]]**", to: "***[[bold]]***")
        // BUG-09: heading recognizes `#\t` and handles multi-line selections.
        assertEdit(.format(.paragraph), from: "#\tTitle<caret>", to: "Title<caret>")
        assertEdit(.format(.heading(level: 2)), from: "[[one\ntwo]]", to: "[[## one\n## two]]")
        // BUG-09: code fence preserves CRLF line endings.
        assertEdit(.format(.codeFence), from: "a\r\n[[code]]\r\nb", to: "a\r\n```\r\n[[code]]\r\n```\r\nb")
        // BUG-09: display math refuses selection containing `$$`.
        XCTAssertNil(MarkdownEditing.apply(
            .format(.insertDisplayMath), to: "a $$ b", selection: NSRange(location: 0, length: 6)
        ))
        // BUG-11: line(containing:) landing on `\n` of CRLF returns the preceding line, not an empty phantom line.
        let crlfLine = MarkdownTextEditingSupport.line(containing: 2, in: "ab\r\ncd" as NSString)
        let crlfMidLine = MarkdownTextEditingSupport.line(containing: 3, in: "ab\r\ncd" as NSString)
        XCTAssertEqual(crlfMidLine.text, crlfLine.text)
        XCTAssertEqual(crlfMidLine.range, NSRange(location: 0, length: 2))
        // BUG-12: proper East Asian width (em-dash = 1, CJK = 2, ZWJ emoji = 2) & code-fence guard.
        XCTAssertEqual(TableEditing.displayWidth(of: "—"), 1)
        XCTAssertEqual(TableEditing.displayWidth(of: "茶"), 2)
        XCTAssertEqual(TableEditing.displayWidth(of: "👨‍👩‍👧‍👦"), 2)
        let fencedTable = "```md\n|a|b|\n|---|---|\n|1|2|\n```"
        XCTAssertNil(MarkdownEditing.apply(.formatTable, to: fencedTable, selection: NSRange(location: 8, length: 0)))
        // BUG-15: blockquoted checkbox toggle & tab-width list outdent.
        assertEdit(.toggleCheckbox, from: "> - [ ] quoted task<caret>", to: "> - [x] quoted task<caret>")
        assertEdit(.insertTab(backwards: true), from: "\t\t- item<caret>", to: "\t- item<caret>")
        // BUG-18: link unwrap rejects control chars in destination.
        XCTAssertNil(MarkdownLinkSelection.label(in: "[a](b\u{0001}c)"))
    }
}

private extension MarkdownEditingTests {
    func assertEdit(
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

        let actualText = apply(edit, to: input.text)
        XCTAssertEqual(actualText, expected.text, file: file, line: line)
        XCTAssertEqual(edit.newSelection, expected.selection, file: file, line: line)
    }

    func apply(_ edit: MarkdownEditResult, to text: String) -> String {
        let mutableText = NSMutableString(string: text)
        mutableText.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        return mutableText as String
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

            let location = raw[..<start.lowerBound].utf16.count
            let length = raw[start.upperBound ..< end.lowerBound].utf16.count
            self.text = text
            selection = NSRange(location: location, length: length)
            return
        }

        guard let cursorRange = raw.range(of: "<caret>") else {
            self.text = raw
            selection = NSRange(location: 0, length: 0)
            return
        }

        var text = raw
        text.removeSubrange(cursorRange)
        self.text = text
        selection = NSRange(location: raw[..<cursorRange.lowerBound].utf16.count, length: 0)
    }
}
