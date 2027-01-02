import Foundation
import MarkdownCore
@testable import SyntaxKit
import XCTest

final class SyntaxRegressionAndIncrementalTests: XCTestCase {
    func testBug10MDXAutolinksFragmentsIdentifiersAndLineSeparators() throws {
        let parser = try MarkdownSyntaxParser()
        // Autolinks must NOT be classified as JSX lines.
        XCTAssertFalse(parser.isMDXJSXLine("<https://example.com>"))
        XCTAssertFalse(parser.isMDXJSXLine("<mailto:hi@example.com>"))
        XCTAssertFalse(parser.isMDXJSXLine("<user@example.com>"))
        // Fragments and _/$ JSX component names ARE JSX lines.
        XCTAssertTrue(parser.isMDXJSXLine("<>"))
        XCTAssertTrue(parser.isMDXJSXLine("</>"))
        XCTAssertTrue(parser.isMDXJSXLine("<_Card />"))
        XCTAssertTrue(parser.isMDXJSXLine("<$Box>"))
        // MDX reads ESM only after `import ` or `export `; the preview shows these as paragraphs.
        XCTAssertTrue(parser.isMDXESMLine("import Card from './Card'"))
        for line in ["import\tCard from './Card'", "import{Card} from './Card'", "export* from './Card'"] {
            XCTAssertFalse(parser.isMDXESMLine(line), line)
        }
        // U+2028 does not split an MDX line into a spurious second line.
        let mdxWithLS = "import Card from './Card'\n<Card title=\"a\u{2028}b\" />\n"
        let tokens = parser.tokens(in: mdxWithLS, fileKind: .mdx)
        XCTAssertTrue(tokens.contains { $0.kind == .tsxTag })
    }

    func testMDXParagraphStartingWithImportKeepsItsInlineMarkup() throws {
        let parser = try MarkdownSyntaxParser()
        for source in ["import**ant** note\n", "export*ed* goods\n"] {
            let whole = NSRange(location: 0, length: source.utf16.count)
            let plan = parser.foldPlan(
                in: source, fileKind: .mdx, visibleRange: whole, selection: NSRange(location: whole.length, length: 0)
            )
            XCTAssertTrue(plan.regions.contains { $0.kind == .strong || $0.kind == .emphasis }, source)
        }
    }

    func testBug13TableOverColumnCapPrecedesContainsTabAndTruncationAndStopsAtHeading() throws {
        let cols = WYSIWYGTableRegion.maximumColumnCount + 1
        let headerLine = "|" + String(repeating: " h |", count: cols)
        let delimLine = "|" + String(repeating: "---|", count: cols)
        let header = try XCTUnwrap(MarkdownTableRowStructure(line: headerLine, lineStart: 0))
        let delim = try XCTUnwrap(MarkdownTableRowStructure(line: delimLine, lineStart: headerLine.utf16.count + 1))
        let text = headerLine + "\n" + delimLine + "\t"
        let region = WYSIWYGTableRegion.make(
            sourceRange: NSRange(location: 0, length: text.utf16.count),
            sourceText: text,
            rows: [header, delim],
            parsedPipeOffsets: [header.pipeOffsets, delim.pipeOffsets],
            placement: .truncated
        )
        XCTAssertEqual(region.rawReason, .overCaps)

        // Small table immediately followed by `# Heading` + huge prose stops at `# Heading`.
        let hugeSection = "# Next Section\n" + String(repeating: String(repeating: "x", count: 80) + "\n", count: 600)
        let doc = "| a | b |\n|---|---|\n| 1 | 2 |\n" + hugeSection
        let visible = MarkdownSyntaxParser.visibleHighlightRange(
            in: doc,
            requestedRange: NSRange(location: 0, length: 10)
        )
        let tpr = MarkdownSyntaxParser.tableParseRange(in: doc, expanding: visible)
        XCTAssertNil(tpr.trailingCut)
    }

    func testBug14HeadingTabAndSingleTildeStrikethroughFold() throws {
        let parser = try MarkdownSyntaxParser()
        let source = "#\tTab Heading\n\nText ~strike~ and ~~double~~.\n"
        let plan = parser.foldPlan(
            in: source, fileKind: .markdown,
            visibleRange: NSRange(location: 0, length: source.utf16.count),
            selection: NSRange(location: source.utf16.count, length: 0)
        )
        let heading = try XCTUnwrap(plan.regions.first { $0.kind == .heading(level: 1) })
        XCTAssertEqual(heading.foldRanges, [NSRange(location: 0, length: 2)])
        let strikes = plan.regions.filter { $0.kind == .strikethrough }
        XCTAssertEqual(strikes.count, 2)
        let ns = source as NSString
        XCTAssertEqual(strikes.map { ns.substring(with: $0.contentRange) }, ["strike", "double"])
    }

    /// The preview pairs only `~` runs of the same length and shows the others as text.
    func testUnequalTildeRunsAreNotAStrikethrough() throws {
        let parser = try MarkdownSyntaxParser()
        for (source, struck) in [
            ("~~a~ b", []), ("a ~b~~ c", []), ("~5 and ~6", []), ("~~a ~b~ c~~", ["a ~b~ c", "b"]),
        ] as [(String, [String])] {
            let length = source.utf16.count
            let plan = parser.foldPlan(
                in: source, fileKind: .markdown, visibleRange: NSRange(location: 0, length: length),
                selection: NSRange(location: length, length: 0)
            )
            let strikes = plan.regions.filter { $0.kind == .strikethrough }
            XCTAssertEqual(strikes.map { (source as NSString).substring(with: $0.contentRange) }, struck, source)
        }
    }

    func testIncrementalReparseMatchesFreshParseExactly() throws {
        let incrementalParser = try MarkdownSyntaxParser()
        let freshParser = try MarkdownSyntaxParser()
        let base = String(repeating: "## Heading\n\nParagraph with **bold** and `code`.\n\n", count: 80)
        _ = incrementalParser.tokens(in: base, fileKind: .markdown)

        let edits: [(Int, Int, String)] = [
            (base.utf16.count - 5, 0, " **new**"),
            (100, 12, "# Changed\n\n"),
            (base.utf16.count / 2, 0, "\n```swift\nlet x = 1\n```\n"),
            (0, 0, "---\ntitle: Top\n---\n\n"),
        ]
        var current = base
        for (loc, len, insert) in edits {
            let ns = NSMutableString(string: current)
            ns.replaceCharacters(
                in: NSRange(location: min(loc, ns.length), length: min(len, ns.length - min(loc, ns.length))),
                with: insert
            )
            current = ns as String
            XCTAssertEqual(
                incrementalParser.tokens(in: current, fileKind: .markdown),
                freshParser.tokens(in: current, fileKind: .markdown)
            )
        }
    }
}
