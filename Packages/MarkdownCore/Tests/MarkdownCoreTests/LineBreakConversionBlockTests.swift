@testable import MarkdownCore
import XCTest

/// Blocks whose line endings are not paragraph line breaks: every operation leaves them
/// alone, and the paragraphs around them still convert.
final class LineBreakConversionBlockTests: XCTestCase {
    func testCompletedExpressionsReleaseTheParagraphAfterAnExport() {
        for statement in [
            "export const small = width < 640",
            "export const small = width <\n\n  640\n  && ready",
            #"export const load = () => import("./example.js")"#,
            #"export const load = () => import /* module */ ("./example.js")"#,
            "export const url = import.meta.url",
        ] {
            let source = doc(statement, "", "one", "two")
            XCTAssertEqual(lineBreakResult(.softToHard, source, fileKind: .mdx), doc(statement, "", #"one\"#, "two"))
        }
    }

    func testCodeAndMathBlocksAreUntouched() {
        assertUntouched("backtick fence", doc("```swift", "let a = 1", "let b = 2", "```"))
        assertUntouched("tilde fence", doc("~~~", "a", "b", "~~~"))
        assertUntouched("unclosed fence", doc("```", "a", "b"))
        assertUntouched("longer closing fence", doc("````", "a", "```", "b", "`````"))
        assertUntouched("indented code", doc("    a", "    b", "", "    c"))
        assertUntouched("math block", doc("$$", "a +", "b", "$$"))
        assertUntouched("math block with meta", doc("$$ math", "a", "b", "$$"))
        assertUntouched("fence in a list item", doc("- item", "", "  ```", "  a", "  b", "  ```"))
        assertUntouched("fence in a block quote", doc("> ```", "> a", "> b", "> ```"))
    }

    func testHTMLBlocksAreUntouched() {
        assertUntouched("div", doc("<div>", "a", "b", "</div>"))
        assertUntouched("comment", doc("<!--", "a", "b", "-->"))
        assertUntouched("script across a blank line", doc("<script>", "a", "", "b", "</script>"))
        assertUntouched("processing instruction", doc("<?php", "a", "b ?>"))
        assertUntouched("declaration", doc("<!DOCTYPE", "html>"))
        assertUntouched("a lone tag", doc("<span>", "a", "b"))
        assertUntouched("a lone closing tag", doc("</span>", "a", "b"))
        assertConversions(.softToHard, [
            LineBreakCase(
                name: "a tag with text after it starts a paragraph",
                source: doc("<span>a</span>", "b"),
                expected: doc(#"<span>a</span>\"#, "b")
            ),
            LineBreakCase(
                name: "a lone tag cannot interrupt a paragraph",
                source: doc("a", "<span>", "b"),
                expected: doc(#"a\"#, #"<span>\"#, "b")
            ),
            LineBreakCase(
                name: "a lone tag interrupts a lazy line",
                source: doc("> a", "<span>", "b"),
                expected: doc("> a", "<span>", "b")
            ),
            LineBreakCase(
                name: "an incomplete tag is text",
                source: doc("<span a=>", "b"),
                expected: doc(#"<span a=>\"#, "b")
            ),
        ])
    }

    func testTablesAreUntouched() {
        assertUntouched("pipes", doc("| a | b |", "| --- | :-: |", "| 1 | 2 |", "| 3 | 4 |"))
        assertUntouched("no outer pipes", doc("a | b", "--|--", "1 | 2"))
        assertUntouched("row without pipes", doc("| a |", "| - |", "b", "c"))
        assertConversions(.softToHard, [
            LineBreakCase(
                name: "the line above the header is a paragraph",
                source: doc("p", "q", "| a | b |", "| - | - |", "| 1 | 2 |"),
                expected: doc(#"p\"#, "q", "| a | b |", "| - | - |", "| 1 | 2 |")
            ),
            LineBreakCase(
                name: "a header and delimiter row with different cell counts are text",
                source: doc("a | b", "| - |", "c"),
                expected: doc(#"a | b\"#, #"| - |\"#, "c")
            ),
            LineBreakCase(
                name: "a dash cell starts a list item, not a delimiter row",
                source: doc("a | b", "- | -", "c | d", "", "e", "f"),
                expected: doc("a | b", #"- | -\"#, "c | d", "", #"e\"#, "f")
            ),
            LineBreakCase(
                name: "a delimiter row without pipes",
                source: doc("x", "a", ":-", "b"),
                expected: doc("x", "a", ":-", "b")
            ),
            LineBreakCase(
                name: "an escaped pipe is cell text",
                source: doc(#"\| a |"#, "| - |", "b", "", "c", "d"),
                expected: doc(#"\| a |"#, "| - |", "b", "", #"c\"#, "d")
            ),
        ])
    }

    func testFrontmatterIsUntouched() {
        assertUntouched("yaml", doc("---", "title: a", "tags: b", "---", ""))
        assertUntouched("toml", doc("+++", "a = 1", "b = 2", "+++"))
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("---", "title: a", "tags: b", "---", "c", "d")),
            doc("---", "title: a", "tags: b", "---", #"c\"#, "d")
        )
        XCTAssertEqual(
            lineBreakResult(.softToHard, "\u{FEFF}" + doc("a", "b")),
            "\u{FEFF}" + doc(#"a\"#, "b")
        )
    }

    func testHeadingsAndThematicBreaksAreUntouched() {
        assertUntouched("ATX", doc("# a", "## b", "###### c"))
        assertUntouched("setext level 1", doc("a", "b", "==="))
        assertUntouched("setext level 2", doc("a", "b", "---"))
        assertUntouched("setext in a block quote", doc("> a", "> b", "> ---"))
        assertUntouched("thematic breaks", doc("a", "***", "b", "- - -", "c", "___"))
        assertConversions(.softToHard, [
            LineBreakCase(
                name: "paragraph after a setext heading",
                source: doc("a", "b", "---", "c", "d"),
                expected: doc("a", "b", "---", #"c\"#, "d")
            ),
            LineBreakCase(
                name: "a lazy underline is paragraph text",
                source: doc("> a", "==="),
                expected: doc(#"> a\"#, "===")
            ),
            LineBreakCase(
                name: "seven hashes are text",
                source: doc("####### a", "b"),
                expected: doc(#"####### a\"#, "b")
            ),
        ])
    }

    func testDefinitionsAreUntouched() {
        assertUntouched("link references", doc("[a]: /a", "[b]: /b", "[c]: /c 'title'"))
        assertUntouched("title on the next line", doc("[a]: /url", "'title'"))
        assertUntouched("destination on the next line", doc("[a]:", "/url"))
        assertUntouched("label over CR LF lines", "[a\r\nb]: /url\r\nparagraph")
        assertUntouched("footnote", doc("[^1]: line one", "line two"))
        assertUntouched("footnote under a paragraph", doc("text", "[^1]: line one", "line two"))
        // A definition cannot interrupt a paragraph: there it is paragraph text.
        XCTAssertEqual(lineBreakResult(.softToHard, doc("text", "[a]: /a")), doc(#"text\"#, "[a]: /a"))
    }

    func testMDXBlocksAreUntouched() {
        assertUntouched("ESM", doc("import A from './a'", "import B from './b'"), fileKind: .mdx)
        assertUntouched(
            "export across a blank line",
            doc("export const meta = {", "  title: 'x',", "", "  tags: []", "}"),
            fileKind: .mdx
        )
        assertUntouched("JSX", doc("<Note", "  title=\"a\"", "  open", "/>"), fileKind: .mdx)
        assertUntouched("JSX tags on one line", doc("<A>", "<B />", "</A>"), fileKind: .mdx)
        assertUntouched(
            "JSX attribute expression across a blank line",
            doc("<Chart data={[", "  1,", "", "  2", "]} />", "after"),
            fileKind: .mdx
        )
        assertUntouched("expression", doc("{", "  a +", "  b", "}"), fileKind: .mdx)
        assertUntouched("comment", doc("{/*", "a", "", "b", "*/}"), fileKind: .mdx)
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("<Note>", "", "line one", "line two", "", "</Note>"), fileKind: .mdx),
            doc("<Note>", "", #"line one\"#, "line two", "", "</Note>")
        )
        // Text right after a tag is a paragraph inside its element; a tag with text after
        // it is paragraph text.
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("<Note>", "line one", "line two", "</Note>"), fileKind: .mdx),
            doc("<Note>", #"line one\"#, "line two", "</Note>")
        )
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("<Note /> a", "b", "{x} c", "d"), fileKind: .mdx),
            doc(#"<Note /> a\"#, #"b\"#, #"{x} c\"#, "d")
        )
        // ESM cannot interrupt a paragraph, and MDX has no indented code.
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("a", "import b from 'c'", "    d", "e"), fileKind: .mdx),
            doc(#"a\"#, #"import b from 'c'\"#, #"    d\"#, "e")
        )
        // In Markdown the same lines are paragraph text.
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("import a", "{b}")),
            doc(#"import a\"#, "{b}")
        )
    }

    func testParagraphsAroundBlocksConvert() {
        let source = doc("a", "b", "", "```", "c", "d", "```", "", "e", "f", "$$", "g", "h", "$$", "i", "j")
        XCTAssertEqual(
            lineBreakResult(.softToHard, source),
            doc(#"a\"#, "b", "", "```", "c", "d", "```", "", #"e\"#, "f", "$$", "g", "h", "$$", #"i\"#, "j")
        )
        XCTAssertEqual(
            lineBreakResult(.softToParagraphs, source),
            doc("a", "", "b", "", "```", "c", "d", "```", "", "e", "", "f", "$$", "g", "h", "$$", "i", "", "j")
        )
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("a", "b", "<div>", "c", "d")),
            doc(#"a\"#, "b", "<div>", "c", "d")
        )
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("a", "b", "# c", "d", "e")),
            doc(#"a\"#, "b", "# c", #"d\"#, "e")
        )
    }

    func testInlineMathOnOneLineIsNotABlock() {
        XCTAssertEqual(lineBreakResult(.softToHard, doc("$$x$$", "b")), doc(#"$$x$$\"#, "b"))
    }
}
