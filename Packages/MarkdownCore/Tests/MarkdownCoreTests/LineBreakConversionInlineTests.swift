@testable import MarkdownCore
import XCTest

/// Line endings inside inline syntax are not converted; the ones next to it are.
final class LineBreakConversionInlineTests: XCTestCase {
    func testFootnoteBeforeParenthesesCanLeaveTheOuterLinkActive() {
        let label = doc("Read [see [^1](note) and", "continue](/guide)")
        assertUntouched("footnote in link", doc(label, "", "[^1]: Background"))
        assertUntouched("code after footnote", doc("Read [^n](foo`one)", "two`", "", "[^n]: Note"))
        assertUntouched("ordinary link without a definition", doc("Read [^1](/guide \"one", "two\")"))
    }

    func testInnerLinksDeactivateEnclosingLinksButImagesDoNot() {
        let nested = doc("[outer *start [inner](/v)](/u)", "end*")
        XCTAssertEqual(lineBreakResult(.softToParagraphs, nested), nested)
        let image = "[outer *start ![inner](/v)](/u)"
        XCTAssertEqual(lineBreakResult(.softToParagraphs, doc(image, "end*")), doc(image, "", "end*"))
        assertUntouched("invalid outer destination", doc("[outer [inner](/v)](foo`a", "b`)"))
    }

    func testLiteralURLDelimitersDoNotHideCodeOrMath() {
        for url in ["https://example.com/", "WWW.example.org/"] {
            for delimiter in ["`", "$"] {
                assertUntouched(
                    url,
                    doc("see " + url + delimiter + "path", "text " + delimiter + "code", "more" + delimiter)
                )
            }
        }
    }

    func testCodeSpansAndMathAreProtected() {
        assertConversions(.softToHard, [
            LineBreakCase(name: "code span", source: doc("a `b", "c` d", "e"), expected: doc("a `b", #"c` d\"#, "e")),
            LineBreakCase(
                name: "double backticks",
                source: doc("``a", "b``", "c"),
                expected: doc("``a", #"b``\"#, "c")
            ),
            LineBreakCase(name: "unclosed backtick", source: doc("a ` b", "c"), expected: doc(#"a ` b\"#, "c")),
            LineBreakCase(
                name: "longer run does not close",
                source: doc("`a", "``", "b`", "c"),
                expected: doc("`a", "``", #"b`\"#, "c")
            ),
            LineBreakCase(name: "escaped backtick", source: doc(#"a \`b"#, "c`"), expected: doc(#"a \`b\"#, "c`")),
            LineBreakCase(name: "inline math", source: doc("$a", "b$", "c"), expected: doc("$a", #"b$\"#, "c")),
            LineBreakCase(
                name: "paired dollars read as math",
                source: doc("costs $5", "and $6", "now"),
                expected: doc("costs $5", #"and $6\"#, "now")
            ),
            LineBreakCase(
                name: "escaped dollars",
                source: doc(#"costs \$5"#, #"and \$6"#, "now"),
                expected: doc(#"costs \$5\"#, #"and \$6\"#, "now")
            ),
        ])
    }

    func testHTMLAndLinksAreProtected() {
        assertConversions(.softToHard, [
            LineBreakCase(
                name: "tag attributes",
                source: doc("a <span", #"class="x">b</span>"#, "c"),
                expected: doc("a <span", #"class="x">b</span>\"#, "c")
            ),
            LineBreakCase(
                name: "comment",
                source: doc("a <!-- b", "c --> d", "e"),
                expected: doc("a <!-- b", #"c --> d\"#, "e")
            ),
            LineBreakCase(name: "less-than sign", source: doc("a < b", "c > d"), expected: doc(#"a < b\"#, "c > d")),
            LineBreakCase(
                name: "link text",
                source: doc("[a", "b](/url)", "c"),
                expected: doc("[a", #"b](/url)\"#, "c")
            ),
            LineBreakCase(
                name: "link destination",
                source: doc("[a](", "/url)", "c"),
                expected: doc("[a](", #"/url)\"#, "c")
            ),
            LineBreakCase(
                name: "link title",
                source: doc(#"[a](/url "t"#, #"u")"#, "c"),
                expected: doc(#"[a](/url "t"#, #"u")\"#, "c")
            ),
            LineBreakCase(
                name: "reference label",
                source: doc("[a", "b][r]", "c"),
                expected: doc("[a", #"b][r]\"#, "c")
            ),
            LineBreakCase(
                name: "image",
                source: doc("![a", "b](x.png)", "c"),
                expected: doc("![a", #"b](x.png)\"#, "c")
            ),
            LineBreakCase(name: "unclosed bracket", source: doc("a [b", "c"), expected: doc(#"a [b\"#, "c")),
            LineBreakCase(
                name: "escaped brackets",
                source: doc(#"a \[b"#, #"c\] d"#),
                expected: doc(#"a \[b\"#, #"c\] d"#)
            ),
            LineBreakCase(
                name: "parentheses in prose",
                source: doc("a (b", "c) d", "e"),
                expected: doc(#"a (b\"#, #"c) d\"#, "e")
            ),
        ])
    }

    func testMDXExpressionsAndTagsAreProtected() {
        assertConversions(.softToHard, [
            LineBreakCase(
                name: "expression",
                source: doc("a {b", "c} d", "e"),
                expected: doc("a {b", #"c} d\"#, "e"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "tag",
                source: doc("a <B", #"c="d" /> e"#, "f"),
                expected: doc("a <B", #"c="d" /> e\"#, "f"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "text between tags",
                source: doc("a <b>c", "d</b> e"),
                expected: doc(#"a <b>c\"#, "d</b> e"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "less-than sign",
                source: doc("a < b", "c"),
                expected: doc(#"a < b\"#, "c"),
                fileKind: .mdx
            ),
            LineBreakCase(
                name: "unbalanced",
                source: doc("a {b", "c", "d"),
                expected: doc("a {b", "c", "d"),
                fileKind: .mdx
            ),
            LineBreakCase(name: "braces in Markdown", source: doc("a {b", "c} d"), expected: doc(#"a {b\"#, "c} d")),
        ])
    }

    func testEmphasisSpanningALineBreakStaysOneParagraph() {
        assertConversions(.softToParagraphs, [
            LineBreakCase(name: "strong", source: doc("**a", "b**"), expected: doc("**a", "b**")),
            LineBreakCase(name: "emphasis then text", source: doc("*a", "b*", "c"), expected: doc("*a", "b*", "", "c")),
            LineBreakCase(name: "underscore", source: doc("_a", "b_"), expected: doc("_a", "b_")),
            LineBreakCase(name: "strikethrough", source: doc("~~a", "b~~"), expected: doc("~~a", "b~~")),
            LineBreakCase(name: "Chinese strong", source: doc("**重點在", "這裡**。"), expected: doc("**重點在", "這裡**。")),
            LineBreakCase(
                name: "spans on separate lines",
                source: doc("**a** b", "c **d**"),
                expected: doc("**a** b", "", "c **d**")
            ),
            LineBreakCase(
                name: "intraword underscores",
                source: doc("snake_case", "more_text"),
                expected: doc("snake_case", "", "more_text")
            ),
            LineBreakCase(name: "unpaired asterisk", source: doc("a * b", "c"), expected: doc("a * b", "", "c")),
            LineBreakCase(
                name: "emphasis inside link text",
                source: doc("[*a*](/u) b", "c"),
                expected: doc("[*a*](/u) b", "", "c")
            ),
        ])
        // A hard break inside emphasis is fine.
        XCTAssertEqual(lineBreakResult(.softToHard, doc("**a", "b**")), doc(#"**a\"#, "b**"))
    }

    func testABackslashThatWouldOpenADelimiterRunIsNotWritten() {
        assertConversions(.softToHard, [
            LineBreakCase(name: "after a space", source: doc("a *", "b*"), expected: doc("a *", "b*")),
            LineBreakCase(name: "after punctuation", source: doc("a.*", "b*"), expected: doc("a.*", "b*")),
            LineBreakCase(name: "alone on the line", source: doc("a", "_", "b_"), expected: doc(#"a\"#, "_", "b_")),
            LineBreakCase(name: "after a word", source: doc("**粗體**", "下一行"), expected: doc(#"**粗體**\"#, "下一行")),
            LineBreakCase(name: "after a Chinese comma", source: doc("好，**", "b**"), expected: doc("好，**", "b**")),
        ])
        assertConversions(.hardToSoft, [
            LineBreakCase(name: "after a space", source: doc(#"a *\"#, "b*"), expected: doc(#"a *\"#, "b*")),
            LineBreakCase(name: "after a word", source: doc(#"**a**\"#, "b"), expected: doc("**a**", "b")),
        ])
        let skipped = lineBreakPlan(.softToHard, doc("a *", "b*")).skippedLineBreaks
        XCTAssertEqual(skipped, [LineBreakConversionSkip(location: 3, reason: .inlineSyntax)])
    }
}
