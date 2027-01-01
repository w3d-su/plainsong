import Foundation
@testable import SyntaxKit
import XCTest

/// Scrolling must not change how a line is read: the visible part of a document gets the tokens it
/// has in a parse of the whole document.
final class VisibleRangeBlockContextTests: XCTestCase {
    func testNestedBlocksKeepTheirMeaningWhenTheirParentScrollsAway() throws {
        func lines(_ make: (Int) -> String) -> String {
            (0 ..< 40).map(make).joined()
        }
        try assertVisiblePartMatchesWholeParse(
            "- parent\n" + lines { "    - child \($0) with **bold**\n" }, at: "    - child 20", kind: .listMarker
        )
        try assertVisiblePartMatchesWholeParse(
            "1. parent\r\n" + lines { "    1. step \($0) with `code`\r\n" }, at: "    1. step 20", kind: .inlineCode
        )
        try assertVisiblePartMatchesWholeParse(
            "- item\n\n" + lines { "    paragraph \($0) with *stress*\n\n" }, at: "    paragraph 20", kind: .emphasis
        )
        try assertVisiblePartMatchesWholeParse(
            "- item\n\n    ```swift\n" + lines { "    let x\($0) = 1\n\n" } + "    ```\n    - after\n",
            at: "    let x20", kind: .codeBlock
        )
    }

    func testInlineMarkupOpenedAboveTheViewportStaysStyled() throws {
        try assertVisiblePartMatchesWholeParse(
            "Before.\n\nSome text *that starts here\nand ends here* after\n", at: "and ends", kind: .emphasis
        )
    }

    func testClosingFenceAfterABlankLineIsNotReadAsAnOpener() throws {
        try assertVisiblePartMatchesWholeParse(
            "~~~\ncode\n\n~~~\n    indented\n\n# Heading\n", at: "    indented", kind: .headingMarker
        )
    }

    func testFoldPlanCoversTheParagraphTheViewportCutsInto() throws {
        let source = "- a\n\n- some **bold\n  text** here\n", text = source as NSString
        let second = NSRange(location: text.range(of: "  text").location, length: 13)
        let part = try MarkdownSyntaxParser().visibleTokensAndFoldPlan(
            in: source, fileKind: .markdown, visibleRange: second, selection: NSRange(location: 0, length: 0)
        )
        let itemStart = text.range(of: "- some").location
        XCTAssertEqual(part.visibleRange.location, itemStart)
        XCTAssertEqual(part.foldPlan.regions.first?.sourceRange, text.range(of: "**bold\n  text**"))
        XCTAssertEqual(part.tokens.first, .init(kind: .listMarker, range: NSRange(location: itemStart, length: 2)))
        XCTAssertFalse(part.tokens.contains { $0.range.location < itemStart })
    }

    /// The lines above are read only up to a limit, and only for their blocks, so one endless list
    /// cannot make typing slow.
    func testContextAboveTheViewportIsBoundedAndNotReported() throws {
        let source = "- parent\n" + String(repeating: "    - child\n", count: 20000)
        let parser = try MarkdownSyntaxParser()
        for start in [9 + 12 * 500, 9 + 12 * 19900] {
            let viewport = NSRange(location: start, length: 600)
            let part = parser.visibleTokensAndFoldPlan(
                in: source, fileKind: .markdown, visibleRange: viewport, selection: NSRange(location: 0, length: 0)
            )
            XCTAssertEqual(part.visibleRange.location, start)
            XCTAssertEqual(part.tokens.first?.range.location, start == 6009 ? start + 4 : start)
        }
    }

    /// Every fence with an indented opener sends the search further up. All of them share one limit.
    func testFencesAboveTheViewportShareTheLimit() {
        let step = "1. step\n   ```sh\nrun\n```\n", source = String(repeating: step, count: 3000) + "last\n"
        let start = (source as NSString).range(of: "last").location
        XCTAssertEqual(MarkdownBlockStart.context(of: NSRange(location: start, length: 5), in: source), start)
        let few = String(repeating: step, count: 3) + "last\n", near = (few as NSString).range(of: "last").location
        XCTAssertEqual(MarkdownBlockStart.context(of: NSRange(location: near, length: 5), in: few), 0)
        // An unindented fence ends every list, so the search stops there however long the fence is.
        let long = "- a\n\n```\n" + String(repeating: "code\n", count: 5000) + "```\n"
        let below = NSRange(location: (long as NSString).length, length: 9)
        XCTAssertEqual(MarkdownBlockStart.context(of: below, in: long + "    code\n"), below.location)
    }

    /// The window can begin right at a line end, which is not the end of a blank line.
    func testTheEdgeOfTheSearchIsNotABlankLine() {
        let row = "| a row of a table | that goes on |\n", text = "wrapped prose with *stress* in it\n"
        for pad in 0 ..< 40 {
            // The rows need their header, which is out of reach. In text any near line will do.
            for (line, above) in [(row, 0), (text, 544)] {
                let source = String(repeating: "x", count: pad) + "\n" + String(repeating: line, count: 1000)
                let start = pad + 1 + line.utf16.count * 900
                let context = MarkdownBlockStart.context(of: NSRange(location: start, length: 600), in: source)
                XCTAssertEqual(start - context, above, "\(pad) \(line)")
            }
        }
    }

    func testTextBelowAnHTMLBlockWithBlankLinesIsNotPartOfIt() throws {
        for (open, close) in [("<pre>", "</pre>"), ("<!--", "-->"), ("<script>", "</SCRIPT>")] {
            try assertVisiblePartMatchesWholeParse(
                "\(open)\n\ncode\n\n\(close)\nText **bold** here\n", at: "Text", kind: .strong
            )
            try assertVisiblePartMatchesWholeParse(
                "\(open)\n\ncode\n\n\(close)\nTitle\n===\n", at: "===", kind: .headingMarker
            )
        }
    }

    /// Text without blank lines is one paragraph. Only its last lines above the viewport are read.
    func testALongParagraphIsReadFromALineNearTheViewport() throws {
        let line = "wrapped prose with **bold** words and *stress* in it\n"
        let source = "Start\n\n" + String(repeating: line, count: 400), start = 7 + line.utf16.count * 200
        let viewport = NSRange(location: start, length: 600), none = NSRange(location: 0, length: 0)
        let parser = try MarkdownSyntaxParser()
        let part = parser.visibleTokensAndFoldPlan(
            in: source, fileKind: .markdown, visibleRange: viewport, selection: none
        )
        let above = start - part.visibleRange.location
        XCTAssertTrue(above > 0 && above <= MarkdownBlockStart.maximumInlineContext, "\(above)")
        XCTAssertEqual(above % line.utf16.count, 0)
        let table = "| a | b |\n| - | - |\n" + String(repeating: "| **x** | y |\n", count: 300)
        let row = NSRange(location: 20 + 14 * 200, length: 600)
        let rows = parser.visibleTokensAndFoldPlan(
            in: table, fileKind: .markdown, visibleRange: row, selection: none
        )
        XCTAssertEqual(rows.visibleRange.location, row.location)
        XCTAssertEqual(rows.tokens.first?.range.location, row.location)
    }

    private func assertVisiblePartMatchesWholeParse(
        _ source: String, at line: String, kind: MarkdownSyntaxToken.Kind,
        file: StaticString = #filePath, testLine: UInt = #line
    ) throws {
        let start = (source as NSString).range(of: line).location
        let visible = NSRange(location: start, length: min(80, source.utf16.count - start))
        func shown(_ tokens: [MarkdownSyntaxToken]) -> [String] {
            tokens.compactMap {
                let part = NSIntersectionRange($0.range, visible)
                return part.length > 0 ? "\($0.kind) \(part)" : nil
            }
        }
        let parser = try MarkdownSyntaxParser()
        let whole = parser.tokens(in: source, fileKind: .markdown)
        XCTAssertTrue(whole.contains { $0.kind == kind }, "fixture has no \(kind)", file: file, line: testLine)
        XCTAssertEqual(
            shown(parser.tokens(in: source, fileKind: .markdown, visibleRange: visible)), shown(whole),
            file: file, line: testLine
        )
        for tables in [false, true] {
            let part = parser.visibleTokensAndFoldPlan(
                in: source, fileKind: .markdown, visibleRange: visible,
                selection: NSRange(location: 0, length: 0), tableRegionsEnabled: tables
            )
            XCTAssertEqual(shown(part.tokens), shown(whole), "tables \(tables)", file: file, line: testLine)
        }
    }
}
