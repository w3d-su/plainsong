@testable import MarkdownCore
import XCTest

/// Paragraphs in block quotes and list items: their prefixes, lazy continuation lines,
/// and the blocks a new paragraph line would otherwise start.
final class LineBreakConversionContainerTests: XCTestCase {
    func testTaskMarkerLineBelongsToTheListItem() {
        for marker in ["- [x]", "- [ ]", "- [X] ", "1. [\t]", "> - [x]"] {
            let prefix = marker.hasPrefix(">") ? ">   " : "   "
            assertUntouched(marker, doc(marker, prefix + "finish"))
        }
        assertUntouched("removing the slash would create a task", doc(#"- [x]\"#, "  text"))
        XCTAssertEqual(
            lineBreakResult(.softToHard, doc("- [x]", "  finish", "  today")),
            doc("- [x]", #"  finish\"#, "  today")
        )
        for line in ["[x]", "- [x] finish", "  [x]"] {
            let start = line == "  [x]" ? "- previous\n\n" : ""
            XCTAssertEqual(
                lineBreakResult(.softToHard, doc(start + line, "  today")),
                doc(start + line + "\\", "  today")
            )
        }
    }

    func testSoftToHardInContainers() {
        assertConversions(.softToHard, [
            LineBreakCase(name: "block quote", source: doc("> a", "> b"), expected: doc(#"> a\"#, "> b")),
            LineBreakCase(name: "lazy quote line", source: doc("> a", "b"), expected: doc(#"> a\"#, "b")),
            LineBreakCase(name: "list item", source: doc("- a", "  b"), expected: doc(#"- a\"#, "  b")),
            LineBreakCase(name: "lazy list line", source: doc("- a", "b"), expected: doc(#"- a\"#, "b")),
            LineBreakCase(
                name: "ordered items",
                source: doc("1. a", "   b", "2. c", "   d"),
                expected: doc(#"1. a\"#, "   b", #"2. c\"#, "   d")
            ),
            LineBreakCase(name: "list in a quote", source: doc("> - a", ">   b"), expected: doc(#"> - a\"#, ">   b")),
            LineBreakCase(
                name: "a bullet interrupts the paragraph",
                source: doc("a", "- b", "c"),
                expected: doc("a", #"- b\"#, "c")
            ),
            LineBreakCase(
                name: "an ordered item from 2 does not interrupt",
                source: doc("a", "2. b"),
                expected: doc(#"a\"#, "2. b")
            ),
            LineBreakCase(
                name: "on a lazy line any ordered marker starts a list",
                source: doc("> a", "2. b"),
                expected: doc("> a", "2. b")
            ),
            LineBreakCase(
                name: "a sibling item is not a lazy line",
                source: doc("1. a", "2. b", "- c", "+ d"),
                expected: doc("1. a", "2. b", "- c", "+ d")
            ),
            LineBreakCase(
                name: "a quote marker ends a lazy run",
                source: doc("- a", "> b", "> c"),
                expected: doc("- a", #"> b\"#, "> c")
            ),
        ])
    }

    func testSoftToParagraphsKeepsQuotePrefixes() {
        assertConversions(.softToParagraphs, [
            LineBreakCase(name: "block quote", source: doc("> a", "> b"), expected: doc("> a", ">", "> b")),
            LineBreakCase(name: "no space after the marker", source: doc(">a", ">b"), expected: doc(">a", ">", ">b")),
            LineBreakCase(
                name: "lazy line gains the marker",
                source: doc("> a", "b"),
                expected: doc("> a", ">", "> b")
            ),
            LineBreakCase(
                name: "nested quote, lazy for the inner one",
                source: doc("> > a", "> b"),
                expected: doc("> > a", "> >", "> > b")
            ),
            LineBreakCase(
                name: "three lines",
                source: doc("> 一", "> 二", "三"),
                expected: doc("> 一", ">", "> 二", ">", "> 三")
            ),
        ])
    }

    func testSoftToParagraphsKeepsListIndentation() {
        assertConversions(.softToParagraphs, [
            LineBreakCase(name: "bullet", source: doc("- a", "  b"), expected: doc("- a", "", "  b")),
            LineBreakCase(name: "lazy bullet line", source: doc("- a", "b"), expected: doc("- a", "", "  b")),
            LineBreakCase(name: "lazy ordered line", source: doc("1. a", "b"), expected: doc("1. a", "", "   b")),
            LineBreakCase(name: "wide marker", source: doc("10. a", "    b"), expected: doc("10. a", "", "    b")),
            LineBreakCase(
                name: "deep indentation would be code",
                source: doc("- a", "      b"),
                expected: doc("- a", "", "  b")
            ),
            LineBreakCase(name: "tab after the marker", source: doc("-\ta", "\tb"), expected: doc("-\ta", "", "    b")),
            LineBreakCase(
                name: "nested lazy line",
                source: doc("- a", "  - b", "c"),
                expected: doc("- a", "  - b", "", "    c")
            ),
            LineBreakCase(
                name: "list in a quote",
                source: doc("> - a", ">   b"),
                expected: doc("> - a", ">", ">   b")
            ),
            LineBreakCase(
                name: "lazy line of a list in a quote",
                source: doc("> - a", "> b"),
                expected: doc("> - a", ">", ">   b")
            ),
            LineBreakCase(
                name: "quote in a list",
                source: doc("- > a", "  > b"),
                expected: doc("- > a", "  >", "  > b")
            ),
            LineBreakCase(
                name: "lazy line of a quote in a list",
                source: doc("- > a", "b"),
                expected: doc("- > a", "  >", "  > b")
            ),
        ])
    }

    func testSoftToParagraphsLeavesLinesThatWouldStartAnotherBlock() {
        let cases: [(name: String, source: String, fileKind: FileKind)] = [
            ("ordered item from 2", doc("a", "2. b"), .markdown),
            ("empty bullet", doc("a", "*"), .markdown),
            ("empty ordered item", doc("a", "1."), .markdown),
            ("a lone tag", doc("a", "<span>"), .markdown),
            ("ESM", doc("a", "import b from 'c'"), .mdx),
            ("link reference definition", doc("a", "[b]: /c"), .markdown),
        ]
        for (name, source, fileKind) in cases {
            let plan = lineBreakPlan(.softToParagraphs, source, fileKind: fileKind)
            XCTAssertEqual(plan.edits, [], name)
            XCTAssertEqual(plan.skippedLineBreaks.map(\.reason), [.blockStructure], name)
            // The line break is still a soft break, so it can become a hard one.
            XCTAssertEqual(lineBreakPlan(.softToHard, source, fileKind: fileKind).convertedLineBreakCount, 1, name)
        }
    }

    func testListItemsThatStartBlank() {
        // An item that starts with a blank line ends at a second blank line.
        XCTAssertEqual(
            lineBreakResult(.softToParagraphs, doc("-", "  a", "  b")),
            doc("-", "  a", "", "  b")
        )
        XCTAssertEqual(lineBreakResult(.softToHard, doc("-", "", "  a", "  b")), doc("-", "", #"  a\"#, "  b"))
        XCTAssertEqual(lineBreakResult(.softToParagraphs, doc("-", "", "  a", "b")), doc("-", "", "  a", "", "b"))
    }
}
