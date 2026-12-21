import Foundation
@testable import MarkdownCore
import XCTest

final class MarkdownTableRowStructureTests: XCTestCase {
    func testTabMatchesAllEditableCellRangesAtEveryCaretOffset() throws {
        let lines = ["a | paragraph", "| H |", "|---|", "| |", "|😀|", #"a\|b|| c |"#, "---|--", " |z |"]
        for ending in ["\r", "\r\n", "\n"] {
            let text = lines.joined(separator: ending)
            let storage = NSMutableAttributedString(string: text)
            var rows: [MarkdownTableRowStructure] = []
            var start = 0
            for line in lines {
                try rows.append(XCTUnwrap(MarkdownTableRowStructure(line: line, lineStart: start)))
                start += line.utf16.count + ending.utf16.count
            }
            let editable = rows.enumerated().filter { $0.offset != 0 && $0.offset != 2 }
                .flatMap { $0.element.cells.map(\.contentRange) }
            for row in rows {
                for caret in row.lineRange.location ... NSMaxRange(row.lineRange) {
                    let anchor = editable.lastIndex { $0.location <= caret }
                    for backwards in [false, true] {
                        let target = anchor.map { $0 + (backwards ? -1 : 1) }
                        let selection = NSRange(location: caret, length: 0)
                        let expected = target.flatMap { editable.indices.contains($0) ? editable[$0] : nil }
                            ?? (row == rows[0] ? nil : selection)
                        let command = MarkdownEditCommand.insertTab(backwards: backwards)
                        let result = MarkdownEditing.apply(command, to: text, selection: selection)
                        let context = "\(ending.debugDescription), \(caret), \(backwards)"
                        XCTAssertEqual(result?.newSelection, expected, context)
                        XCTAssertEqual(
                            MarkdownEditing.apply(command, in: storage, selection: selection),
                            result,
                            context
                        )
                    }
                }
            }
        }
    }

    func testRepeatedTabAtTableEdgesConsumesNativeInputWithoutReplacingSelection() throws {
        let source = "中文|日本語\n---|---\n韓國|👍🏽尾"
        let storage = NSMutableAttributedString(string: source)
        for (key, start, edge) in [("\t", "韓國", "👍🏽尾"), ("\u{19}", "日本語", "中文")] {
            let command = try XCTUnwrap(MarkdownEditCommand(typedText: key, fileKind: .markdown))
            let initial = (source as NSString).range(of: start)
            let selected = (source as NSString).range(of: edge)
            let first = MarkdownEditing.apply(command, in: storage, selection: initial)
            XCTAssertEqual(first?.newSelection, selected)

            let expected = MarkdownEditResult(
                replacementRange: NSRange(location: selected.location, length: 0),
                replacementString: "",
                newSelection: selected
            )
            XCTAssertEqual(MarkdownEditing.apply(command, in: storage, selection: selected), expected)
            XCTAssertEqual(MarkdownEditing.apply(command, to: source, selection: selected), expected)
        }
    }

    func testAbsolutePipeOffsetsMustFitInInt() {
        XCTAssertNil(MarkdownTableRowStructure(line: "|a|", lineStart: -1))
        XCTAssertNil(MarkdownTableRowStructure(line: "|a|", lineStart: .max - 2))
        XCTAssertEqual(MarkdownTableRowStructure(line: "|a|", lineStart: .max - 3)?.pipeOffsets, [.max - 3, .max - 1])
    }

    func testFormattingTableMovesSplitOutputCaretPastTheCompleteScalar() throws {
        for ending in ["\r", "\r\n", "\n"] {
            let prefix = "段落😀" + ending
            let source = prefix + "😀|x" + ending + "-|-"
            let storage = NSMutableAttributedString(string: source)
            let input = NSRange(location: prefix.utf16.count + 3, length: 0)
            let edit = try XCTUnwrap(MarkdownEditing.apply(.formatTable, in: storage, selection: input))
            XCTAssertEqual(edit, MarkdownEditing.apply(.formatTable, to: source, selection: input))
            storage.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
            XCTAssertEqual(storage.string, prefix + "| 😀  | x   |" + ending + "| --- | --- |")
            XCTAssertEqual(edit.newSelection, NSRange(location: prefix.utf16.count + 4, length: 0))
            XCTAssertEqual(
                storage.attributedSubstring(from: NSRange(location: input.location - 1, length: 2)).string,
                "😀"
            )
        }
    }

    func testRowWithOuterPipesHasExactCellAndPipeRanges() throws {
        let line = "| 123|234 |  345  |"
        let row = try XCTUnwrap(MarkdownTableRowStructure(line: line, lineStart: 10))

        XCTAssertEqual(row.lineRange, NSRange(location: 10, length: 19))
        XCTAssertTrue(row.hasLeadingPipe)
        XCTAssertTrue(row.hasTrailingPipe)
        XCTAssertEqual(row.pipeOffsets, [10, 15, 20, 28])
        XCTAssertEqual(row.cells.map(\.trimmedText), ["123", "234", "345"])
        XCTAssertEqual(row.cells.map(\.contentRange), [
            NSRange(location: 12, length: 3),
            NSRange(location: 16, length: 3),
            NSRange(location: 23, length: 3),
        ])
        XCTAssertEqual(row.cells.map(\.rawRange), [
            NSRange(location: 11, length: 4),
            NSRange(location: 16, length: 4),
            NSRange(location: 21, length: 7),
        ])
        XCTAssertFalse(row.isDelimiterRow)
    }

    func testOuterPipesAreOptionalAndKeepEdgeCellRanges() throws {
        let row = try XCTUnwrap(MarkdownTableRowStructure(line: "a | b", lineStart: 0))

        XCTAssertFalse(row.hasLeadingPipe)
        XCTAssertFalse(row.hasTrailingPipe)
        XCTAssertEqual(row.pipeOffsets, [2])
        XCTAssertEqual(row.cells.map(\.contentRange), [
            NSRange(location: 0, length: 1),
            NSRange(location: 4, length: 1),
        ])
    }

    func testEscapedPipeIsCellContentAndEscapedBackslashIsNot() throws {
        let escaped = try XCTUnwrap(MarkdownTableRowStructure(line: #"| a \| b | c |"#, lineStart: 0))
        XCTAssertEqual(escaped.cells.map(\.trimmedText), [#"a \| b"#, "c"])

        let backslash = try XCTUnwrap(MarkdownTableRowStructure(line: #"| a \\| b |"#, lineStart: 0))
        XCTAssertEqual(backslash.cells.map(\.trimmedText), [#"a \\"#, "b"])
    }

    func testEmptyCellsKeepARestingPlaceForTheCaret() throws {
        let row = try XCTUnwrap(MarkdownTableRowStructure(line: "|   || x |", lineStart: 0))

        // An all-space cell keeps its first space; a cell with no characters is empty.
        XCTAssertEqual(row.cells.map(\.contentRange), [
            NSRange(location: 1, length: 1),
            NSRange(location: 5, length: 0),
            NSRange(location: 7, length: 1),
        ])
    }

    func testDelimiterRowReportsAlignments() throws {
        let row = try XCTUnwrap(MarkdownTableRowStructure(line: "| --- | :--- | :---: | ---: |", lineStart: 0))

        XCTAssertTrue(row.isDelimiterRow)
        XCTAssertEqual(row.cells.map(\.alignment), [.none, .left, .center, .right])
    }

    func testMalformedDelimiterDoesNotConvertParagraphTextIntoATable() {
        for cell in [":", "::", "-:-", "-- --", "::--", "--::"] {
            let text = "| Heading |\n| \(cell) |\n| Body |"
            XCTAssertNil(MarkdownEditing.apply(.formatTable, to: text, selection: NSRange(location: 2, length: 0)),
                         cell)
        }
    }

    func testNavigationWhitespaceLookupCoversAllDelimiterPadding() {
        let range = CharacterSet(charactersIn: "\u{0}" ... "\u{3000}")
        XCTAssertTrue(range.isSuperset(of: .whitespaces))
    }

    func testDeepNavigationRecognizesUnicodePaddedDelimiterAboveUnframedRows() {
        let header = "甲|乙\r\n\u{3000}---|---\u{2009}\r\n"
        for (row, width) in [("茶|葉", 1), ("😀|😀", 2)] {
            let prefix = header + String(repeating: row + "\r\n", count: 1024)
            let text = prefix + "字|😀"
            let caret = NSRange(location: prefix.utf16.count, length: 0)
            let next = MarkdownEditing.apply(.insertTab(backwards: false), to: text, selection: caret)
            XCTAssertEqual(next?.newSelection, NSRange(location: caret.location + 2, length: 2))
            let previous = MarkdownEditing.apply(.insertTab(backwards: true), to: text, selection: caret)
            XCTAssertEqual(previous?.newSelection, NSRange(location: caret.location - 2 - width, length: width))
        }
    }

    func testDeepNavigationChecksEscapingAcrossBufferEdges() {
        for ending in ["\n", "\r", "\r\n"] {
            let rows = String(repeating: "|茶|x|" + ending, count: 20)
            for slashes in [1, 2, 3, 4] {
                let boundary = String(repeating: "\\", count: slashes) + "|" + String(repeating: "x", count: 4095)
                let prefix = "a|b" + ending + "-|-" + ending + rows + boundary + ending + rows
                let source = prefix + "left|right"
                let caret = NSRange(location: source.utf16.count, length: 0)
                let edit = MarkdownEditing.apply(.insertTab(backwards: true), to: source, selection: caret)
                XCTAssertEqual(
                    edit?.newSelection,
                    slashes.isMultiple(of: 2) ? NSRange(location: prefix.utf16.count, length: 4) : nil
                )
            }
        }
    }

    func testDeepNavigationUsesCurrentHeaderWidthAndKeepsBodyDelimitersSelectable() throws {
        let header = "one|two"
        let source = header + "\r\n-|-|-\r\n" + String(repeating: "one|two\r\n", count: 90) + "left|right"
        let storage = NSMutableAttributedString(string: source)
        func moveBack() -> MarkdownEditResult? {
            MarkdownEditing.apply(.insertTab(backwards: true), in: storage,
                                  selection: NSRange(location: storage.length, length: 0))
        }
        XCTAssertNil(moveBack())
        storage.replaceCharacters(in: NSRange(location: 0, length: header.utf16.count), with: "one|two|three")
        XCTAssertEqual(moveBack()?.newSelection, NSRange(location: storage.length - 10, length: 4))
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length),
                                  with: "a|b\n- | -\n" + String(repeating: "- | -\n", count: 90) + "left|right")
        let caret = NSRange(location: storage.length - 10, length: 0)
        let edit = try XCTUnwrap(MarkdownEditing.apply(.insertTab(backwards: true), in: storage, selection: caret))
        XCTAssertEqual(edit.newSelection, NSRange(location: caret.location - 2, length: 1))
    }

    func testLineWithoutUnescapedPipeIsNotARow() {
        XCTAssertNil(MarkdownTableRowStructure(line: "plain text", lineStart: 0))
        XCTAssertNil(MarkdownTableRowStructure(line: #"a \| b"#, lineStart: 0))
    }

    func testTableHelperTabUsesTheSharedCellContentRanges() throws {
        let text = "| 123|234 |  345  |\n| --- | --- | --- |\n| a | b | c |"
        let row = try XCTUnwrap(MarkdownTableRowStructure(line: "| 123|234 |  345  |", lineStart: 0))
        let result = try XCTUnwrap(TableEditing.handleTab(
            in: text,
            selection: NSRange(location: row.cells[0].contentRange.location, length: 0),
            backwards: false
        ))

        XCTAssertEqual(result.newSelection, row.cells[1].contentRange)
    }
}
