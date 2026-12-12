@testable import MarkdownCore
import XCTest

/// Sources the engine once read differently from the preview's parser (micromark through
/// remark-parse, remark-gfm, remark-math and remark-mdx), each with the line breaks the
/// preview reads as soft breaks, recorded from that parser. Soft to hard may convert
/// fewer of them, where a backslash would change more than the break, but never another.
final class LineBreakConversionDifferentialTests: XCTestCase {
    private struct PreviewCase {
        let name: String
        let lines: [String]
        var fileKind: FileKind = .markdown
        /// Lines, from 0, whose line ending the preview reads as a soft break.
        let previewSoftBreaks: [Int]
        /// The lines soft to hard converts.
        let converted: [Int]
    }

    private let markdownCases = [
        PreviewCase(
            name: "a lone tag interrupts a lazy line",
            lines: ["- a", "<span>", "c", "d"],
            previewSoftBreaks: [2],
            converted: []
        ),
        PreviewCase(
            name: "so does a closing raw-text tag",
            lines: ["- text", "</pre>", "a", "b"],
            previewSoftBreaks: [2],
            converted: []
        ),
        PreviewCase(
            name: "a lone tag in a paragraph",
            lines: ["a", "<span>", "b"],
            previewSoftBreaks: [0, 1],
            converted: [0, 1]
        ),
        PreviewCase(
            name: "a tag with text after it",
            lines: ["<span>a</span>", "b", "c"],
            previewSoftBreaks: [0, 1],
            converted: [0, 1]
        ),
        PreviewCase(
            name: "a delimiter row without pipes",
            lines: ["x", "a", ":-", "b"],
            previewSoftBreaks: [],
            converted: []
        ),
        PreviewCase(
            name: "a dash cell starts a list item",
            lines: ["a | b", "- | -", "c | d"],
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: "cell counts differ",
            lines: ["a | b", "| - |", "c"],
            previewSoftBreaks: [0, 1],
            converted: [0, 1]
        ),
        PreviewCase(
            name: "an escaped pipe",
            lines: ["p", "q", #"\| a |"#, "| - |", "b"],
            previewSoftBreaks: [0],
            converted: [0]
        ),
        PreviewCase(
            name: "an empty item inside a new quote is text",
            lines: ["p", ">  *", "b", "c"],
            previewSoftBreaks: [1, 2],
            converted: [2]
        ),
        PreviewCase(
            name: "an ordered item on a lazy line",
            lines: ["> a", "2. b", "c"],
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(name: "a sibling item", lines: ["1. a", "2. b", "   c"], previewSoftBreaks: [1], converted: [1]),
        PreviewCase(
            name: "a list after a table",
            lines: ["| a |", "| - |", "- x", "y", "", "z", "w"],
            previewSoftBreaks: [2, 5],
            converted: [5]
        ),
        PreviewCase(
            name: "a footnote definition",
            lines: ["[^1]: a", "    b", "", "c", "d"],
            previewSoftBreaks: [0, 3],
            converted: [3]
        ),
        PreviewCase(name: "an empty item marker", lines: ["a", "* ", "b"], previewSoftBreaks: [0, 1], converted: [0]),
        PreviewCase(
            name: "a literal autolink",
            lines: ["see https://e.com", "b", "c"],
            previewSoftBreaks: [0, 1],
            converted: [1]
        ),
        PreviewCase(
            name: "a definition label over two lines",
            lines: ["[a", "b]: /url", "paragraph", "", "[a b]"],
            previewSoftBreaks: [],
            converted: []
        ),
    ]

    private let mdxCases = [
        PreviewCase(
            name: "JSX flow",
            lines: ["a", "<X />", "b", "c"],
            fileKind: .mdx,
            previewSoftBreaks: [2],
            converted: [2]
        ),
        PreviewCase(
            name: "JSX text",
            lines: ["a", "<X /> t", "b"],
            fileKind: .mdx,
            previewSoftBreaks: [0, 1],
            converted: [0, 1]
        ),
        PreviewCase(
            name: "expression flow",
            lines: ["a", "{x}", "b", "c"],
            fileKind: .mdx,
            previewSoftBreaks: [2],
            converted: [2]
        ),
        PreviewCase(
            name: "ESM cannot interrupt",
            lines: ["a", "import x from 'y'", "b"],
            fileKind: .mdx,
            previewSoftBreaks: [0, 1],
            converted: [0, 1]
        ),
        PreviewCase(
            name: "multi-line JSX flow",
            lines: ["a", "<X", #"  y="1""#, "/>", "b", "c"],
            fileKind: .mdx,
            previewSoftBreaks: [4],
            converted: [4]
        ),
        PreviewCase(
            name: "multi-line JSX text",
            lines: ["a", "<X", #"  y="1""#, "/> t", "b"],
            fileKind: .mdx,
            previewSoftBreaks: [0, 3],
            converted: [0, 3]
        ),
        PreviewCase(
            name: "no indented code",
            lines: ["- a", "", "      b", "c", "d"],
            fileKind: .mdx,
            previewSoftBreaks: [2, 3],
            converted: [2, 3]
        ),
        PreviewCase(
            name: "an indented heading",
            lines: ["    # h", "a", "b"],
            fileKind: .mdx,
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: "wide list marker spacing",
            lines: ["-      a", "       b", "c"],
            fileKind: .mdx,
            previewSoftBreaks: [0, 1],
            converted: [0, 1]
        ),
        PreviewCase(
            name: "a paragraph inside an element",
            lines: ["<Note>", "line one", "line two", "</Note>"],
            fileKind: .mdx,
            previewSoftBreaks: [1],
            converted: [1]
        ),
    ]

    func testSoftToHardConvertsOnlyWhatThePreviewReadsAsSoftBreaks() {
        for item in markdownCases + mdxCases + Self.closerCases {
            let source = item.lines.joined(separator: "\n")
            let plan = lineBreakPlan(.softToHard, source, fileKind: item.fileKind)
            let lines = plan.edits.map { lineIndex(of: $0.range.location, in: source) }
            XCTAssertEqual(lines, item.converted, item.name)
            XCTAssertTrue(Set(item.converted).isSubset(of: item.previewSoftBreaks), item.name)
        }
    }

    /// Removing a hard break's backslash must not leave a line that starts a block.
    func testHardToSoftKeepsBackslashesWhoseLineWouldStartABlock() {
        assertConversions(.hardToSoft, [
            LineBreakCase(name: "setext underline", source: doc("a", #"---\"#, "b"), expected: doc("a", #"---\"#, "b")),
            LineBreakCase(name: "a lone backslash", source: doc(#"a\"#, #"\"#, "b"), expected: doc("a", #"\"#, "b")),
            LineBreakCase(name: "a lone tag", source: doc(#"<b>\"#, "c"), expected: doc(#"<b>\"#, "c")),
            LineBreakCase(name: "an empty list item", source: doc(#"- \"#, "  c"), expected: doc(#"- \"#, "  c")),
            LineBreakCase(
                name: "a literal autolink",
                source: doc(#"https://e.com\"#, "b"),
                expected: doc(#"https://e.com\"#, "b")
            ),
        ])
    }

    /// A new paragraph must not split a JSX element, end on an MDX `<`, come before a
    /// literal autolink an earlier unclosed `[` keeps as text, or come before a definition
    /// label that goes on over the next line, which would then start a definition.
    func testSoftToParagraphsKeepsSpansThatNeedOneParagraph() {
        assertConversions(.softToParagraphs, [
            LineBreakCase(
                name: "JSX element",
                source: doc("a <b>c", "d</b> e", "f"),
                expected: doc("a <b>c", "d</b> e", "", "f"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "tag at the line end",
                source: doc("a <b>", "c</b>", "d"),
                expected: doc("a <b>", "c</b>", "", "d"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "MDX less-than at the line end",
                source: doc("a <", "b"),
                expected: doc("a <", "b"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "a literal autolink later",
                source: doc("a [", "b", "www.e.com c", "d"),
                expected: doc("a [", "b", "www.e.com c", "", "d")
            ),
            LineBreakCase(
                name: "a definition label over two lines",
                source: doc("text", "[a", "b]: /a"),
                expected: doc("text", "[a", "b]: /a")
            ),
        ])
        XCTAssertEqual(lineBreakResult(.softToHard, doc("a <", "b"), fileKind: .mdx), doc("a <", "b"))
    }

    private func lineIndex(of offset: Int, in source: String) -> Int {
        (source as NSString).substring(to: offset).count(where: { $0 == "\n" })
    }
}

extension LineBreakConversionDifferentialTests {
    /// A unit that would end a construct, inside a quoted part or a literal that does not
    /// end it, keeps the line endings after it in the construct.
    private static let closerCases = [
        PreviewCase(
            name: "> in a quoted attribute value",
            lines: [#"text <span title=">"#, #"abc">next</span>"#, "c"],
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: ") in a link title",
            lines: [#"[a](/x "t)"#, #"u") c"#, "d"],
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: ") in a single-quoted link title",
            lines: ["[a](/x 't)", "u') c", "d"],
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: ") in a title after a <…> destination",
            lines: [#"[a](<b c> "t)"#, #"u") d"#, "e"],
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: "} in a regular expression",
            lines: ["text {/[}]/.test(value)", #"? "yes" : "no"} done"#, "e"],
            fileKind: .mdx,
            previewSoftBreaks: [1],
            converted: [1]
        ),
        PreviewCase(
            name: "division beside braces",
            lines: ["a {f(b / 2, {c: d / 3},", "e)} f", "g"],
            fileKind: .mdx,
            previewSoftBreaks: [1],
            converted: [1]
        ),
    ]
}

extension LineBreakConversionDifferentialTests {
    func testESMContinuesAcrossBlankLinesUntilTheStatementEnds() {
        let exports = [
            doc("export const items = [", #"  "a","#, "", #"  "b","#, #"  "c""#, "]"),
            doc("export const x = (", "  1", "", "  + 2", "  + 3", ")"),
            doc("export const x =", "", "  a", "  + b"),
            doc("export const x = a + // more", "", "  b", "  + c"),
            doc("export const x = flag ?", "", "  a", "  : b"),
            doc("export const f = x =>", "", "  x", "  + 1"),
            doc("export const x", "", "  = a", "  + b"),
            doc("export const x = flag ? { foo: 1 }", "", "  : b", "  + c"),
            doc("import {x}", "", "from", "'a'"),
            doc("export function f()", "", "{", "  return 2", "}"),
            doc("export const x = a,", "", "  y = b", "  + c"),
            doc("export const x = a &&", "", "  b", "  || c"),
            doc("export const x = a ?", "  b :", "", "  c", "  + d"),
        ]
        for source in exports {
            assertUntouched("ESM has no soft breaks", source, fileKind: .mdx)
            XCTAssertEqual(
                lineBreakResult(.softToHard, doc(source, "", "one", "two"), fileKind: .mdx),
                doc(source, "", #"one\"#, "two")
            )
        }
    }

    func testMDXExpressionLineEndingsAreNotProse() {
        let expressions = [
            doc("a {typeof /[}]/.exec(value)", #" || "fallback"} b"#),
            doc("text {(() => { return /}/ })()", #"? "yes" : "no"} done"#),
            doc("text {(() => { if (a) /}/.test(x) })()", "&& 1} done"),
            doc("text {x++ / f({ a: 1 / 2 })", "&& 1} done"),
            doc("text {x-- / f({ a: 1 / 2 })", "&& 1} done"),
            doc("text {`a ${`}`}`", "&& 1} done"),
            doc(#"text {<Box title="a"#, #"}" />"#, "&& 1} done"),
            doc("{", #""a \"#, #"}""#, "+ b", "}"),
        ]
        for expression in expressions {
            for ending in ["\n", "\r", "\r\n"] {
                let source = expression.replacingOccurrences(of: "\n", with: ending)
                assertUntouched(expression, source, fileKind: .mdx)
            }
        }
        let comment = "{x // }\r+ y} text\rnext"
        XCTAssertEqual(lineBreakResult(.softToHard, comment, fileKind: .mdx), "{x // }\r+ y} text\\\rnext")
    }

    func testFailedInlineOpenersDoNotHideCodeOrLinks() {
        for source in [
            doc("[a](foo `code)", "bar` baz)"),
            doc(#"[a](foo [b](/x "t))"#, #"u")"#),
            doc("a <b `code>", "more`"),
            doc("a </b `code>", "more`"),
            doc("a <b`code>", "more`"),
            doc("a <!--> `code -->", "more`"),
            doc("a <!---> `code -->", "more`"),
        ] {
            assertUntouched("no soft break inside code or link title", source)
        }
    }

    func testOverlappingMDXFlowProbesStopAtTheirOwnLine() {
        for (opener, closer) in [("{/*", "*/ 1} prose"), ("<Box", "/> prose")] {
            let width = opener.utf16.count
            let source = String(repeating: opener + "\n", count: 1000) + closer
            var scanner = MarkdownParagraphScanner(units: Array(source.utf16), fileKind: .mdx)
            XCTAssertNil(scanner.mdxFlowStart(at: 0, lineEnd: width))
            for start in stride(from: width + 1, to: 1000 * (width + 1), by: width + 1) {
                guard case .unsureLeaf = scanner.mdxFlowStart(at: start, lineEnd: start + width) else {
                    return XCTFail("Repeated multiline probe at offset \(start)")
                }
            }
        }
    }

    func testConversionCannotCreateATable() {
        let cases: [(LineBreakConversionOperation, String)] = [
            (.softToHard, doc("a | b |", "--- | --- | ---")),
            (.hardToSoft, doc(#"a | b | \"#, "--- | ---", "c | d")),
            (.hardToSoft, doc(#"> a | b |  \"#, "> --- | ---", "> c | d")),
        ]
        for (operation, source) in cases {
            let plan = lineBreakPlan(operation, source)
            XCTAssertTrue(plan.isEmpty)
            XCTAssertEqual(plan.skippedLineBreaks.map(\.reason), [.blockStructure])
        }
    }

    func testLeadingZeroDoesNotInterruptAndMixedBracketsPreserveEmphasis() {
        for marker in ["01.", "01)", "0001."] {
            let source = doc("a", marker + " b", "c")
            XCTAssertEqual(lineBreakResult(.softToParagraphs, source), doc("a", marker + " b", "", "c"))
            XCTAssertEqual(lineBreakResult(.softToHard, source), doc("a\\", marker + " b\\", "c"))
        }
        let emphasis = doc("*a [b*](/u)", "[d*]")
        XCTAssertEqual(lineBreakResult(.softToParagraphs, emphasis), emphasis)
    }

    func testSofteningAMixedHardBreakTakesOnePass() {
        for (line, soft) in [(#"a  \"#, "a"), (#"a\   \"#, #"a\ "#), (#"a\\  \"#, #"a\\"#), (#"a \"#, "a ")] {
            let result = lineBreakResult(.hardToSoft, doc(line, "b"))
            XCTAssertEqual(result, doc(soft, "b"))
            XCTAssertTrue(lineBreakPlan(.hardToSoft, result).isEmpty)
        }
    }
}
