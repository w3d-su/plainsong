import Foundation
@testable import SyntaxKit
import XCTest

/// What a line means depends neither on which part of the document is on screen, nor on a word that
/// only starts like an MDX import.
final class SyntaxParserConsistencyTests: XCTestCase {
    func testClosingFenceAfterABlankLineIsNotReadAsAnOpener() throws {
        try assertVisiblePartMatchesWholeParse(
            "~~~\ncode\n\n~~~\n    indented\n\n# Heading\n", at: "    indented", kind: .headingMarker
        )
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
