@testable import MarkdownCore
import XCTest

/// Selection-limited conversion, line endings, and the result API an editor applies.
final class LineBreakConversionScopeTests: XCTestCase {
    private let fourLines = doc("a", "b", "c", "d")

    func testSelectionConvertsTheLineBreaksItOverlaps() {
        // "b\nc": only the terminator after "b" is inside.
        XCTAssertEqual(
            lineBreakResult(.softToHard, fourLines, scope: .selection(NSRange(location: 2, length: 3))),
            doc("a", #"b\"#, "c", "d")
        )
        // A whole-line selection includes the last line's terminator.
        XCTAssertEqual(
            lineBreakResult(.softToHard, fourLines, scope: .selection(NSRange(location: 2, length: 4))),
            doc("a", #"b\"#, #"c\"#, "d")
        )
        XCTAssertEqual(
            lineBreakResult(.softToParagraphs, fourLines, scope: .selection(NSRange(location: 1, length: 1))),
            doc("a", "", "b", "c", "d")
        )
        XCTAssertEqual(
            lineBreakPlan(.softToHard, fourLines, scope: .selection(NSRange(location: 1, length: 0))).edits,
            []
        )
    }

    func testSelectionAcrossParagraphsAndCJKText() {
        let source = doc("甲", "乙", "", "丙", "丁")
        let whole = NSRange(location: 0, length: (source as NSString).length)
        XCTAssertEqual(
            lineBreakResult(.softToHard, source, scope: .selection(whole)),
            doc(#"甲\"#, "乙", "", #"丙\"#, "丁")
        )
        // From "乙" through "丙": a paragraph's last line and the blank line end no line break.
        XCTAssertEqual(
            lineBreakResult(.softToHard, source, scope: .selection(NSRange(location: 2, length: 4))),
            source
        )
        let hardSource = doc(#"甲\"#, "乙", "", #"丙\"#, "丁")
        XCTAssertEqual(
            lineBreakResult(.hardToSoft, hardSource, scope: .selection(NSRange(location: 6, length: 3))),
            doc(#"甲\"#, "乙", "", "丙", "丁")
        )
    }

    func testEditsKeepEachLinesOwnTerminator() {
        assertConversions(.softToHard, [
            LineBreakCase(name: "CRLF", source: "a\r\nb\r\nc", expected: "a\\\r\nb\\\r\nc"),
            LineBreakCase(name: "CR", source: "a\rb", expected: "a\\\rb"),
            LineBreakCase(name: "CRLF quote", source: "> a\r\n> b\r\n", expected: "> a\\\r\n> b\r\n"),
        ])
        assertConversions(.hardToSoft, [
            LineBreakCase(name: "CRLF", source: "a\\\r\nb  \r\nc", expected: "a\r\nb\r\nc"),
            LineBreakCase(name: "CR", source: "a  \rb", expected: "a\rb"),
        ])
        assertConversions(.softToParagraphs, [
            LineBreakCase(name: "CRLF", source: "a\r\nb\r\nc", expected: "a\r\n\r\nb\r\n\r\nc"),
            LineBreakCase(name: "CR", source: "a\rb", expected: "a\r\rb"),
            LineBreakCase(name: "mixed", source: "a\r\nb\nc", expected: "a\r\n\r\nb\n\nc"),
            LineBreakCase(name: "CRLF quote", source: "> a\r\n> b", expected: "> a\r\n>\r\n> b"),
            LineBreakCase(name: "CR lazy list line", source: "- a\rb", expected: "- a\r\r  b"),
        ])
        assertUntouched("CRLF fence", "```\r\na\r\nb\r\n```")
        assertUntouched("CR table", "| a |\r| - |\r| 1 |")
    }

    func testEditsAreMinimalAndOrdered() {
        let plan = lineBreakPlan(.softToParagraphs, doc("> a", "b", "", "c", "d"))
        XCTAssertEqual(plan.edits, [
            LineBreakConversionEdit(range: NSRange(location: 4, length: 0), replacement: ">\n> "),
            LineBreakConversionEdit(range: NSRange(location: 9, length: 0), replacement: "\n"),
        ])
        XCTAssertEqual(plan.convertedLineBreakCount, 2)
        XCTAssertEqual(plan.operation, .softToParagraphs)
        XCTAssertFalse(plan.isEmpty)

        let softened = lineBreakPlan(.hardToSoft, doc(#"a\  "#, "b"))
        XCTAssertEqual(
            softened.edits,
            [LineBreakConversionEdit(range: NSRange(location: 3, length: 1), replacement: "")]
        )
    }

    func testCombinedEditAppliesEverythingAsOneChange() throws {
        let source = doc("x", "", "a", "b", "c")
        let plan = lineBreakPlan(.softToHard, source)
        let combined = plan.combinedEdit(in: source)
        XCTAssertEqual(
            combined,
            LineBreakConversionEdit(range: NSRange(location: 4, length: 2), replacement: "\\\nb\\")
        )
        let applied = try (source as NSString).replacingCharacters(
            in: XCTUnwrap(combined?.range),
            with: XCTUnwrap(combined?.replacement)
        )
        XCTAssertEqual(applied, plan.applied(to: source))
        XCTAssertNil(lineBreakPlan(.softToHard, "a").combinedEdit(in: "a"))
    }

    func testConvertedRangesAndSelectionMapping() {
        let source = doc("a", "b", "c")
        let plan = lineBreakPlan(.softToHard, source)
        XCTAssertEqual(plan.convertedRanges, [NSRange(location: 1, length: 1), NSRange(location: 4, length: 1)])
        // The whole text stays selected, with both backslashes.
        XCTAssertEqual(plan.convertedRange(for: NSRange(location: 0, length: 5)), NSRange(location: 0, length: 7))
        // A selection ending where a backslash goes takes it in; one starting there does not.
        XCTAssertEqual(plan.convertedRange(for: NSRange(location: 0, length: 1)), NSRange(location: 0, length: 2))
        XCTAssertEqual(plan.convertedRange(for: NSRange(location: 1, length: 2)), NSRange(location: 2, length: 3))
        // A caret moves with the text after it, and past a backslash written at it.
        XCTAssertEqual(plan.convertedRange(for: NSRange(location: 4, length: 0)), NSRange(location: 6, length: 0))
        XCTAssertEqual(plan.convertedRange(for: NSRange(location: 1, length: 0)), NSRange(location: 2, length: 0))

        let removal = lineBreakPlan(.hardToSoft, doc("a   ", "b"))
        XCTAssertEqual(removal.convertedRanges, [NSRange(location: 1, length: 0)])
        // A caret inside removed spaces moves to where they were.
        XCTAssertEqual(removal.convertedRange(for: NSRange(location: 3, length: 0)), NSRange(location: 1, length: 0))
        XCTAssertEqual(removal.convertedRange(for: NSRange(location: 0, length: 6)), NSRange(location: 0, length: 3))
    }

    func testSkippedLineBreaksAreReported() {
        let plan = lineBreakPlan(.softToParagraphs, doc("`a", "b`", "c", "2. d", "e"))
        XCTAssertEqual(plan.skippedLineBreaks, [
            LineBreakConversionSkip(location: 2, reason: .inlineSyntax),
            LineBreakConversionSkip(location: 7, reason: .blockStructure),
        ])
        XCTAssertEqual(plan.convertedLineBreakCount, 2)
        XCTAssertEqual(plan.applied(to: doc("`a", "b`", "c", "2. d", "e")), doc("`a", "b`", "", "c", "2. d", "", "e"))
    }

    func testLargeDocumentStaysLinear() {
        let paragraph = String(repeating: "這是一行文字，有 `code` 與 **粗體**。\n", count: 20) + "\n"
        let source = String(repeating: paragraph, count: 500)
        let plan = lineBreakPlan(.softToParagraphs, source)
        XCTAssertEqual(plan.convertedLineBreakCount, 19 * 500)
        XCTAssertEqual(
            lineBreakResult(.softToHard, lineBreakResult(.hardToSoft, source)).count,
            source.count + 19 * 500
        )
    }

    func testBug08MDXBalanceIdentifiersAndBug18UnsortedEditSafety() {
        // BUG-08: identifiers like class_name / const2 / import_data must not stick unbalanced.
        var balance = MarkdownMDXBalance(mode: .script)
        let js = Array("export let x = class_name + const2 + import_data".utf16)
        balance.consumeLine(js, from: 0, to: js.count)
        XCTAssertTrue(balance.isBalanced)

        // BUG-18: unsorted or overlapping edits must not crash applied(to:).
        let conv = LineBreakConversion(
            operation: .softToHard,
            edits: [
                LineBreakConversionEdit(range: NSRange(location: 3, length: 1), replacement: "X"),
                LineBreakConversionEdit(range: NSRange(location: 1, length: 1), replacement: "Y"),
                LineBreakConversionEdit(range: NSRange(location: 3, length: 2), replacement: "Z"),
            ],
            skippedLineBreaks: []
        )
        XCTAssertEqual(conv.applied(to: "012345"), "012X45")
    }
}
