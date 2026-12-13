@testable import MarkdownCore
import XCTest

/// The three line-break conversions on plain paragraphs, Traditional Chinese text, the
/// last line of a paragraph, and round trips.
final class LineBreakConversionTests: XCTestCase {
    func testTabsMakeTheWholeTrailingWhitespaceRunSoft() {
        for suffix in ["\t  ", "  \t  ", "  \t"] {
            let line = "first" + suffix
            let source = doc(line, "second")
            XCTAssertEqual(lineBreakResult(.hardToSoft, source), source)
            XCTAssertEqual(lineBreakResult(.softToHard, source), doc(line + "\\", "second"))
            XCTAssertEqual(lineBreakResult(.softToParagraphs, source), doc(line, "", "second"))
            XCTAssertEqual(lineBreakResult(.hardToSoft, doc(line + "\\", "second")), source)
        }
    }

    func testSoftToHardAppendsABackslash() {
        assertConversions(.softToHard, [
            LineBreakCase(name: "lines", source: doc("a", "b", "c"), expected: doc(#"a\"#, #"b\"#, "c")),
            LineBreakCase(
                name: "Traditional Chinese",
                source: doc("春眠不覺曉，", "處處聞啼鳥。", "夜來風雨聲，", "花落知多少。"),
                expected: doc(#"春眠不覺曉，\"#, #"處處聞啼鳥。\"#, #"夜來風雨聲，\"#, "花落知多少。")
            ),
            LineBreakCase(
                name: "a backslash break stays",
                source: doc(#"a\"#, "b", "c"),
                expected: doc(#"a\"#, #"b\"#, "c")
            ),
            LineBreakCase(name: "a two-space break stays", source: doc("a  ", "b"), expected: doc("a  ", "b")),
            LineBreakCase(name: "one trailing space is soft", source: doc("a ", "b"), expected: doc(#"a \"#, "b")),
            LineBreakCase(name: "a trailing tab is soft", source: doc("a\t", "b"), expected: doc("a\t\\", "b")),
            LineBreakCase(
                name: "an escaped backslash is text",
                source: doc(#"a\\"#, "b"),
                expected: doc(#"a\\\"#, "b")
            ),
            LineBreakCase(name: "last line keeps its terminator", source: "a\nb\n", expected: "a\\\nb\n"),
            LineBreakCase(
                name: "two paragraphs",
                source: doc("a", "b", "", "c", "d"),
                expected: doc(#"a\"#, "b", "", #"c\"#, "d")
            ),
            LineBreakCase(name: "one-line paragraphs", source: doc("a", "", "b"), expected: doc("a", "", "b")),
            LineBreakCase(name: "emoji", source: doc("😀 a", "b 😀"), expected: doc(#"😀 a\"#, "b 😀")),
            LineBreakCase(name: "indented continuation", source: doc("a", "      b"), expected: doc(#"a\"#, "      b")),
        ])
    }

    func testHardToSoftRemovesBothForms() {
        assertConversions(.hardToSoft, [
            LineBreakCase(name: "backslash", source: doc(#"a\"#, "b"), expected: doc("a", "b")),
            LineBreakCase(name: "two spaces", source: doc("a  ", "b"), expected: doc("a", "b")),
            LineBreakCase(name: "more spaces", source: doc("a     ", "b"), expected: doc("a", "b")),
            LineBreakCase(name: "both lines", source: doc(#"甲\"#, "乙  ", "丙"), expected: doc("甲", "乙", "丙")),
            LineBreakCase(name: "soft break stays", source: doc("a ", "b"), expected: doc("a ", "b")),
            LineBreakCase(name: "an escaped backslash is text", source: doc(#"a\\"#, "b"), expected: doc(#"a\\"#, "b")),
            LineBreakCase(name: "three backslashes", source: doc(#"a\\\"#, "b"), expected: doc(#"a\\"#, "b")),
            LineBreakCase(
                name: "a backslash before the spaces keeps one space",
                source: doc(#"a\  "#, "b"),
                expected: doc(#"a\ "#, "b")
            ),
            LineBreakCase(name: "spaces before a tab are soft", source: doc("a  \t", "b"), expected: doc("a  \t", "b")),
            LineBreakCase(
                name: "a paragraph's last line is not a break",
                source: doc(#"a\"#, #"b\"#, "", "c  ", "d  "),
                expected: doc("a", #"b\"#, "", "c", "d  ")
            ),
        ])
    }

    func testSoftToParagraphsInsertsBlankLines() {
        assertConversions(.softToParagraphs, [
            LineBreakCase(name: "lines", source: doc("a", "b", "c"), expected: doc("a", "", "b", "", "c")),
            LineBreakCase(
                name: "Traditional Chinese",
                source: doc("第一段的第一行，", "第一段的第二行。"),
                expected: doc("第一段的第一行，", "", "第一段的第二行。")
            ),
            LineBreakCase(name: "trailing space stays", source: doc("a ", "b"), expected: doc("a ", "", "b")),
            LineBreakCase(name: "hard breaks stay", source: doc(#"a\"#, "b", "c"), expected: doc(#"a\"#, "b", "", "c")),
            LineBreakCase(name: "small indentation stays", source: doc("a", "  b"), expected: doc("a", "", "  b")),
            LineBreakCase(
                name: "deep indentation would be code",
                source: doc("a", "     b"),
                expected: doc("a", "", "b")
            ),
            LineBreakCase(name: "a tab would be code", source: doc("a", "\tb"), expected: doc("a", "", "b")),
            LineBreakCase(name: "last line terminator", source: "a\nb\n", expected: "a\n\nb\n"),
        ])
    }

    func testAParagraphLastLineIsNeverTouched() {
        for operation in LineBreakConversionOperation.allCases {
            XCTAssertEqual(lineBreakPlan(operation, #"only line\"#).edits, [], "\(operation)")
            XCTAssertEqual(lineBreakPlan(operation, "only line  \n").edits, [], "\(operation)")
            XCTAssertEqual(lineBreakPlan(operation, "").edits, [], "\(operation)")
        }
    }

    func testSoftToHardToSoftReturnsTheOriginal() {
        let documents = [
            doc("a", "b", "", "c ", "d"),
            doc("春眠不覺曉，", "處處聞啼鳥。", "", "> 夜來風雨聲，", "> 花落知多少。"),
            doc("- 一", "  二", "- 三", "四"),
            doc(#"a\\"#, "b", "`c", "d`", "e"),
            "a\r\nb\r\n\r\n1. c\r\n   d\r\n",
            "a\rb\r",
            doc("---", "title: x", "---", "a", "b", "```", "c", "d", "```"),
        ]
        for source in documents {
            let hard = lineBreakResult(.softToHard, source)
            XCTAssertNotEqual(hard, source)
            XCTAssertEqual(lineBreakResult(.hardToSoft, hard), source, source.debugDescription)
        }
    }

    func testHardToSoftToHardReturnsBackslashBreaks() {
        let documents = [
            doc(#"a\"#, "b", "", #"> c\"#, "> d"),
            doc(#"甲\"#, #"乙\"#, "丙"),
        ]
        for source in documents {
            let soft = lineBreakResult(.hardToSoft, source)
            XCTAssertNotEqual(soft, source)
            XCTAssertEqual(lineBreakResult(.softToHard, soft), source, source.debugDescription)
        }
        // Two-space breaks come back as backslashes, the owner's chosen form.
        XCTAssertEqual(lineBreakResult(.softToHard, lineBreakResult(.hardToSoft, doc("a  ", "b"))), doc(#"a\"#, "b"))
    }

    func testConvertingTwiceChangesNothingMore() {
        let source = doc("a", "b", "", "> c", "d", "", "- e", "  f")
        for operation in LineBreakConversionOperation.allCases {
            let once = lineBreakResult(operation, source)
            XCTAssertEqual(lineBreakPlan(operation, once).edits, [], "\(operation)")
        }
    }
}
