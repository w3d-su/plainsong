@testable import MarkdownCore
import XCTest

/// Enter, table formatting and ordered-list numbering on CRLF and CR documents, on
/// paragraph text next to a table, and on list numbers past CommonMark's nine digits.
final class MarkdownEditingLineEndingTests: XCTestCase {
    func testUnquotingMapsTheCaretThroughThePrefixWithoutCrossingTheLineBreak() throws {
        for ending in ["\n", "\r", "\r\n"] {
            let previous = "> 😀" + ending
            let start = previous.utf16.count
            for (line, offset, expectedLine, expectedOffset) in [
                ("> 𐀀", 0, "𐀀", 0), ("> 𐀀", 1, "𐀀", 0), ("> 𐀀", 2, "𐀀", 0),
                (">𐀀", 0, "𐀀", 0), ("  > 𐀀", 1, "  𐀀", 1), ("  > 𐀀", 3, "  𐀀", 2),
                ("  > 𐀀", 6, "  𐀀", 4),
            ] {
                let text = previous + line
                let caret = NSRange(location: start + offset, length: 0)
                let edit = try XCTUnwrap(MarkdownEditing.apply(.format(.quote), to: text, selection: caret))
                XCTAssertEqual(apply(edit, to: text), previous + expectedLine)
                XCTAssertEqual(edit.newSelection, NSRange(location: start + expectedOffset, length: 0))
                let storage = NSMutableAttributedString(string: text)
                XCTAssertEqual(MarkdownEditing.apply(.format(.quote), in: storage, selection: caret), edit)
            }
        }
    }

    func testScalarBoundariesExcludeOutOfBoundsOffsets() {
        let text: NSString = "😀"
        XCTAssertFalse(text.isScalarBoundary(at: -1))
        XCTAssertTrue(text.isScalarBoundary(at: 0))
        XCTAssertFalse(text.isScalarBoundary(at: 1))
        XCTAssertTrue(text.isScalarBoundary(at: 2))
        XCTAssertFalse(text.isScalarBoundary(at: 3))
    }

    func testEnterInHeaderAddsFirstBodyRowAndPreservesDelimiter() throws {
        let heading = "| 茶 | B |"
        let delimiter = "|---|:---:| \t"
        for tail in ["", "\r|1|2|\r", "\n|1|2|\n", "\r\n|1|2|\r\n"] {
            let head = heading + "  \r\n" + delimiter
            let text = head + tail
            let end = head.utf16.count
            let ending = tail.first.map(String.init) ?? "\r\n"
            let caret = NSRange(location: heading.utf16.count, length: 0)
            let command = MarkdownEditCommand.insertNewline(fileKind: .markdown)
            let edit = try XCTUnwrap(MarkdownEditing.apply(command, to: text, selection: caret))
            XCTAssertEqual(edit.replacementRange, NSRange(location: end, length: 0))
            XCTAssertEqual(apply(edit, to: text), head + ending + "|  |  |" + tail)
            XCTAssertEqual(edit.newSelection, NSRange(location: end + ending.utf16.count + 2, length: 1))
        }
    }

    func testInvalidNativeSelectionsAreRefusedAndMathKeepsItsClamping() {
        let text = "字😀"
        let invalid = [
            NSRange(location: .max, length: 0), NSRange(location: -1, length: 1), NSRange(location: 1, length: .max),
            NSRange(location: 0, length: -1), NSRange(location: 4, length: 0),
        ]
        let commands: [MarkdownEditCommand] = [
            .insertNewline(fileKind: .markdown), .insertTab(backwards: false), .formatTable, .toggleCheckbox,
            .type("(", fileKind: .markdown), .format(.bold),
        ]
        for selection in invalid {
            for command in commands {
                XCTAssertNil(MarkdownEditing.apply(command, to: text, selection: selection))
            }
            for command in [MarkdownEditCommand.format(.insertInlineMath), .format(.insertDisplayMath)] {
                let clamped = MarkdownTextEditingSupport.clamped(selection, to: text)
                XCTAssertEqual(MarkdownEditing.apply(command, to: text, selection: selection),
                               MarkdownEditing.apply(command, to: text, selection: clamped))
            }
        }
    }

    func testUTF16RangeContainmentAndClippingAtIntegerLimits() {
        XCTAssertTrue(NSRange(location: 3, length: 0).fits(inUTF16Length: 3))
        XCTAssertFalse(NSRange(location: NSNotFound, length: 0).fits(inUTF16Length: .max))
        XCTAssertFalse(NSRange(location: 1, length: .max).fits(inUTF16Length: .max))
        XCTAssertFalse(NSRange(location: 0, length: 0).fits(inUTF16Length: -1))
        XCTAssertEqual(NSRange(location: -2, length: 3).clipped(toUTF16Length: 5), NSRange(location: 0, length: 1))
        XCTAssertEqual(NSRange(location: .min, length: .max).clipped(toUTF16Length: 5), NSRange(location: 0, length: 0))
        XCTAssertEqual(NSRange(location: 2, length: .max).clipped(toUTF16Length: 5), NSRange(location: 2, length: 3))
    }

    func testStorageAndStringValidateTheSameUTF16SelectionsAfterMutation() {
        let storage = NSMutableAttributedString(string: "🍵茶")
        for suffix in ["", "e\u{301}\r\n", "🫖"] {
            storage.append(NSAttributedString(string: suffix))
            let source = storage.string
            var boundaries: Set = [0]
            var offset = 0
            for scalar in source.unicodeScalars {
                offset += scalar.utf16.count
                boundaries.insert(offset)
            }
            for limit in 0 ... storage.length + 1 {
                for start in 0 ... limit {
                    let selection = NSRange(location: start, length: limit - start)
                    let command = MarkdownEditCommand.type("(", fileKind: .markdown)
                    let fromString = MarkdownEditing.apply(command, to: source, selection: selection)
                    XCTAssertEqual(fromString != nil, boundaries.contains(start) && boundaries.contains(limit))
                    XCTAssertEqual(MarkdownEditing.apply(command, in: storage, selection: selection), fromString)
                }
            }
        }
    }

    func testNativePairingReadsTheCurrentClosingCharacterAndSelection() {
        let storage = NSMutableAttributedString(string: "🍵)終")
        let caret = NSRange(location: 2, length: 0)
        let closing = MarkdownEditCommand.type(")", fileKind: .markdown)
        XCTAssertEqual(MarkdownEditing.apply(closing, in: storage, selection: caret)?.newSelection,
                       NSRange(location: 3, length: 0))
        storage.replaceCharacters(in: NSRange(location: 2, length: 1), with: ">")
        XCTAssertNil(MarkdownEditing.apply(closing, in: storage, selection: caret))
        XCTAssertNil(MarkdownEditing.apply(.type(">", fileKind: .markdown), in: storage, selection: caret))
        XCTAssertEqual(MarkdownEditing.apply(.type(">", fileKind: .mdx), in: storage, selection: caret)?.newSelection,
                       NSRange(location: 3, length: 0))
        let wrap = MarkdownEditing.apply(.type("[", fileKind: .markdown), in: storage,
                                         selection: NSRange(location: 0, length: 2))
        XCTAssertEqual(wrap?.replacementString, "[🍵]")
        XCTAssertEqual(wrap?.newSelection, NSRange(location: 1, length: 2))
        XCTAssertNil(MarkdownEditing.apply(closing, in: storage, selection: NSRange(location: .max, length: 1)))
    }

    func testListEnterUsesTheDocumentLineEnding() {
        assertEnter(in: "- one\r\n- two", at: 5, gives: "- one\r\n- \r\n- two", caret: 9)
        assertEnter(in: "1. one\r\n2. two", at: 6, gives: "1. one\r\n2. \r\n3. two", caret: 11)
        // The last line has no terminator of its own: the previous line's is used.
        assertEnter(in: "- a\r\n- b", at: 8, gives: "- a\r\n- b\r\n- ", caret: 12)
        assertEnter(in: "- a\r- b", at: 7, gives: "- a\r- b\r- ", caret: 10)
        assertEnter(in: "- a", at: 3, gives: "- a\n- ", caret: 6)
    }

    func testCodeFenceEnterUsesTheDocumentLineEnding() {
        assertEnter(in: "intro\r\n```", at: 10, gives: "intro\r\n```\r\n\r\n```", caret: 12)
    }

    func testTableEnterUsesTheDocumentLineEnding() {
        let text = "| A | B |\r\n| --- | --- |\r\n| one | two |"
        let length = (text as NSString).length
        let edit = MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: text,
            selection: NSRange(location: length, length: 0)
        )
        XCTAssertEqual(edit.map { apply($0, to: text) }, text + "\r\n|  |  |")
        XCTAssertEqual(edit?.newSelection, NSRange(location: length + 4, length: 1))
    }

    func testFormatTableKeepsCRLFRows() {
        let text = "|A|B|\r\n|---|---|\r\n|1|2|\r\nafter\r\n"
        for caret in [1, 9, 20] {
            XCTAssertEqual(
                formatTable(text, caret: caret),
                "| A   | B   |\r\n| --- | --- |\r\n| 1   | 2   |\r\nafter\r\n",
                "caret \(caret)"
            )
        }
    }

    func testFormatTableLeavesAPipedParagraphLineAboveTheHeaderAlone() {
        let text = "Use a | b here\n| a | b |\n|---|---|\n| 1 | 2 |"
        let formatted = "Use a | b here\n| a   | b   |\n| --- | --- |\n| 1   | 2   |"
        XCTAssertEqual(formatTable(text, caret: (text as NSString).length), formatted)
        XCTAssertEqual(formatTable(text, caret: 16), formatted)
        // The paragraph line is not part of any table.
        XCTAssertNil(MarkdownEditing.apply(.formatTable, to: text, selection: NSRange(location: 3, length: 0)))
        XCTAssertNil(MarkdownEditing.apply(
            .insertTab(backwards: false),
            to: text,
            selection: NSRange(location: 3, length: 0)
        ))
    }

    func testDelimiterRowWithoutHeaderIsNotATable() {
        XCTAssertNil(MarkdownEditing.apply(
            .formatTable,
            to: "|---|---|\n| 1 | 2 |",
            selection: NSRange(location: 12, length: 0)
        ))
    }

    func testDashesCanBeTheHeaderTextAboveAMatchingDelimiter() {
        let prefix = "|lonely|\n"
        let header = "|-----|--|"
        let source = prefix + header + "\n|:--|--:|\n|x|y|"
        XCTAssertNil(formatTable(source, caret: 2))
        XCTAssertEqual(formatTable(source, caret: prefix.utf16.count + 1),
                       prefix + "| ----- | --  |\n| :---- | --: |\n| x     | y   |")
        let text = source as NSString
        let firstBody = text.range(of: "x")
        let edit = MarkdownEditing.apply(.insertTab(backwards: true), to: source,
                                         selection: NSRange(location: firstBody.location, length: 0))
        XCTAssertEqual(edit?.newSelection, NSRange(location: prefix.utf16.count + 7, length: 2))
    }

    func testInvalidPipeLineSeparatesTablesOnBothSides() {
        for boundary in [#"escaped \| pipe"#, "|"] {
            let prefix = "|A|\r\n|---|\r\n|first|\r\n"
            let suffix = "|B|\n|---|\n|last|"
            let text = prefix + boundary + "\r" + suffix
            XCTAssertNil(formatTable(text, caret: prefix.utf16.count))
            XCTAssertEqual(formatTable(text, caret: text.utf16.count),
                           prefix + boundary + "\r| B    |\n| ---- |\n| last |")
            XCTAssertNil(MarkdownEditing.apply(.insertTab(backwards: true), to: text,
                                               selection: NSRange(location: prefix.utf16.count, length: 0)))
        }
    }

    func testDashesInBodyCellsRemainTextAndAllowNavigation() {
        let text = "|A|\r\n|---|\r|-----|\n|字|"
        let dash = (text as NSString).range(of: "-----")
        XCTAssertEqual(formatTable(text, caret: dash.location), "| A     |\r\n| ----- |\r| ----- |\n| 字    |")
        let tab = MarkdownEditing.apply(.insertTab(backwards: true), to: text,
                                        selection: NSRange(location: text.utf16.count, length: 0))
        XCTAssertEqual(tab?.newSelection, dash)
    }

    func testMismatchedDelimiterCanPrecedeAValidTable() {
        let paragraph = "| one |\n|---|---|\n"
        let text = paragraph + "| A |\n|---|\n| b |"
        XCTAssertNil(formatTable(text, caret: 2))
        XCTAssertEqual(formatTable(text, caret: text.utf16.count), paragraph + "| A   |\n| --- |\n| b   |")
    }

    func testClampingLongMathSelectionFitsRemainingUTF16Units() {
        XCTAssertEqual(MarkdownTextEditingSupport.clamped(NSRange(location: 1, length: .max), to: "a😀b"),
                       NSRange(location: 1, length: 3))
    }

    func testOrderedListNumbersStopAtNineDigits() {
        assertEnter(
            in: "999999999. x",
            at: 12,
            gives: "999999999. x\n1000000000. ",
            caret: 25
        )
        // Ten or more digits are paragraph text in CommonMark. Int.max - 1 used to trap
        // while computing the renumbering start.
        let tooLong = [
            "1234567890. x",
            "9223372036854775806. x",
            "9223372036854775807) x",
            "99999999999999999999. x",
        ]
        for line in tooLong {
            let caret = (line as NSString).length
            XCTAssertNil(
                MarkdownEditing.apply(
                    .insertNewline(fileKind: .markdown),
                    to: line,
                    selection: NSRange(location: caret, length: 0)
                ),
                line
            )
            XCTAssertNil(
                MarkdownEditing.apply(
                    .insertTab(backwards: false),
                    to: line,
                    selection: NSRange(location: caret, length: 0)
                ),
                line
            )
        }
    }

    private func assertEnter(
        in text: String,
        at location: Int,
        gives expected: String,
        caret: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let edit = MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: text,
            selection: NSRange(location: location, length: 0)
        ) else {
            return XCTFail("Expected an edit for \(text.debugDescription)", file: file, line: line)
        }
        XCTAssertEqual(apply(edit, to: text), expected, file: file, line: line)
        XCTAssertEqual(edit.newSelection, NSRange(location: caret, length: 0), file: file, line: line)
    }

    private func formatTable(_ text: String, caret: Int) -> String? {
        MarkdownEditing.apply(.formatTable, to: text, selection: NSRange(location: caret, length: 0))
            .map { apply($0, to: text) }
    }

    private func apply(_ edit: MarkdownEditResult, to text: String) -> String {
        let mutableText = NSMutableString(string: text)
        mutableText.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        return mutableText as String
    }

    func testEnterBetweenTheHalvesOfACRLFPairIsLeftToTheTextView() {
        for (text, caret) in [("```\r\ncode", 4), ("1. a\r\n2. b", 5), ("- a\r\n- b", 4), ("- \r\nb", 3)] {
            let selection = NSRange(location: caret, length: 0)
            for typed in [false, true] {
                XCTAssertNil(MarkdownEditing.apply(
                    .insertNewline(fileKind: .markdown), to: text, selection: selection, afterTypingFence: typed
                ), text)
            }
        }
    }
}

extension MarkdownEditingLineEndingTests {
    func testCommandsPreserveScalarsWhenSelectionsSplitSurrogatePairs() {
        let source = "前😀e\u{301}後"
        let storage = NSMutableAttributedString(string: source)
        let commands: [MarkdownEditCommand] = [
            .format(.insertInlineMath), .format(.insertDisplayMath), .format(.bold), .type("(", fileKind: .markdown),
        ]
        for command in commands {
            for selection in [NSRange(location: 2, length: 0), NSRange(location: 1, length: 1),
                              NSRange(location: 2, length: 1), NSRange(location: 2, length: .max)]
            {
                XCTAssertNil(MarkdownEditing.apply(command, to: source, selection: selection))
                XCTAssertNil(MarkdownEditing.apply(command, in: storage, selection: selection))
            }
            for selection in [NSRange(location: 1, length: 2), NSRange(location: 4, length: 1)] {
                let edit = MarkdownEditing.apply(command, in: storage, selection: selection)
                XCTAssertNotNil(edit)
                XCTAssertEqual(edit, MarkdownEditing.apply(command, to: source, selection: selection))
            }
        }
    }
}
