import Foundation
import MarkdownCore
import SyntaxKit
import XCTest

/// A viewport whose first line is a `---` or `+++` thematic break is not frontmatter.
final class MidDocumentThematicBreakTests: XCTestCase {
    private func source(marker: String) -> (text: String, breakLocation: Int) {
        let prefix = String(repeating: "paragraph\n\n", count: 5)
        let body = "\(marker)\n\n# Heading **bold**\n\n| a | b |\n| - | - |\n| 1 | 2 |\n\n\(marker)\n\ntail *em*\n"
        return (prefix + body, prefix.utf16.count)
    }

    func testVisibleTokensKeepMarkdownBetweenTwoThematicBreaks() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            let (text, location) = source(marker: marker)
            let visible = NSRange(location: location, length: 10)
            XCTAssertEqual(
                MarkdownSyntaxParser.visibleHighlightRange(in: text, requestedRange: visible).location,
                location
            )

            let tokens = parser.tokens(in: text, fileKind: .markdown, visibleRange: visible)
            let full = parser.tokens(in: text, fileKind: .markdown).filter { $0.range.location >= location }

            XCTAssertFalse(tokens.contains { $0.kind == .frontmatter }, marker)
            XCTAssertEqual(tokens, full, marker)
            XCTAssertTrue(tokens.contains { $0.kind == .headingText(level: 1) }, marker)
        }
    }

    func testFoldPlanKeepsFoldsAndTablesBetweenTwoThematicBreaks() throws {
        let parser = try MarkdownSyntaxParser()
        let (text, location) = source(marker: "---")
        let nsText = text as NSString
        let visible = NSRange(location: location, length: 10)

        let result = parser.visibleTokensAndFoldPlan(
            in: text,
            fileKind: .markdown,
            visibleRange: visible,
            selection: NSRange(location: 0, length: 0),
            tableRegionsEnabled: true
        )
        XCTAssertFalse(result.tokens.contains { $0.kind == .frontmatter })
        XCTAssertEqual(
            result.foldPlan.regions.first { $0.kind == .strong }?.sourceRange,
            nsText.range(of: "**bold**")
        )
        XCTAssertEqual(result.foldPlan.tableRegions.count, 1)
        XCTAssertEqual(result.foldPlan.tableRegions.first?.sourceRange.location, nsText.range(of: "| a |").location)

        let plan = WYSIWYGFoldParser(parser: parser).foldPlan(
            in: text,
            fileKind: .markdown,
            visibleRange: visible,
            selection: NSRange(location: 0, length: 0),
            tableRegionsEnabled: true
        )
        XCTAssertEqual(plan.regions, result.foldPlan.regions)
        XCTAssertEqual(plan.tableRegions, result.foldPlan.tableRegions)
    }

    func testLeadingFrontmatterIsStillFrontmatter() throws {
        let text = "---\ntitle: x\n---\n\n# Heading\n"
        let tokens = try MarkdownSyntaxParser().tokens(
            in: text,
            fileKind: .markdown,
            visibleRange: NSRange(location: 0, length: 5)
        )
        XCTAssertEqual(tokens.first { $0.kind == .frontmatter }?.range, NSRange(location: 0, length: 17))
        XCTAssertTrue(tokens.contains { $0.kind == .frontmatterKey })
    }

    func testIndentedOpeningFenceKeepsMarkdownTokensAtTheirDocumentOffsets() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            let source = "  \(marker)\r\n\r\n# 標題 😀 **bold**\r\n\r\n\(marker)\r\n"
            let heading = (source as NSString).range(of: "標題")
            let start = NSRange(location: 0, length: 1)
            XCTAssertNil(MarkdownFenceScanner.frontmatterRange(in: source))
            for kind in [FileKind.markdown, .mdx] {
                let full = parser.tokens(in: source, fileKind: kind)
                XCTAssertFalse(full.contains { $0.kind == .frontmatter })
                XCTAssertEqual(full.first { $0.kind == .headingText(level: 1) }?.range.location, heading.location)
                for viewport in [start, heading] {
                    let range = MarkdownSyntaxParser.visibleHighlightRange(in: source, requestedRange: viewport)
                    let expected = full.filter { $0.range.location >= range.location }
                    XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: viewport), expected)
                    let result = parser.visibleTokensAndFoldPlan(
                        in: source, fileKind: kind, visibleRange: viewport, selection: start
                    )
                    XCTAssertEqual(result.tokens, expected)
                    XCTAssertEqual(
                        result.foldPlan.regions.first { $0.kind == .strong }?.sourceRange,
                        (source as NSString).range(of: "**bold**")
                    )
                }
            }
        }
    }

    func testIndentedThematicBreakBeforeSetextHeading() throws {
        let parser = try MarkdownSyntaxParser()
        for indentation in 1 ... 3 {
            let source = String(repeating: " ", count: indentation) + "---\ntitle: x\n---\nbody\n"
            let title = (source as NSString).range(of: "title: x")
            for kind in [FileKind.markdown, .mdx] {
                let tokens = parser.tokens(in: source, fileKind: kind)
                XCTAssertEqual(tokens.first { $0.kind == .headingText(level: 2) }?.range.location, title.location)
                XCTAssertEqual(tokens, parser.tokens(in: source, fileKind: kind, visibleRange: title))
            }
        }
    }

    func testDeeplyIndentedOpeningFenceKeepsFollowingHeading() throws {
        let parser = try MarkdownSyntaxParser()
        for indentation in ["    ", "\t", String(repeating: " ", count: 256), String(repeating: "\t", count: 64)] {
            for marker in ["---", "+++"] {
                let source = "\(indentation)\(marker)\n\n# Heading\n\n\(marker)\n"
                let heading = (source as NSString).range(of: "Heading")
                let start = NSRange(location: 0, length: 1)
                for kind in [FileKind.markdown, .mdx] {
                    for tokens in [
                        parser.tokens(in: source, fileKind: kind),
                        parser.tokens(in: source, fileKind: kind, visibleRange: start),
                        parser.visibleTokensAndFoldPlan(
                            in: source, fileKind: kind, visibleRange: start, selection: start
                        ).tokens,
                    ] {
                        XCTAssertFalse(tokens.contains { $0.kind == .frontmatter })
                        XCTAssertEqual(tokens.first { $0.kind == .headingText(level: 1) }?.range, heading)
                    }
                }
            }
        }
    }

    func testRetainedBOMBeforeIndentedOpeningFenceKeepsHeadingAndFoldOffsets() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            for indentation in ["  ", "\t", String(repeating: " ", count: 256)] {
                let source = "\u{FEFF}\(indentation)\(marker)\r\n\r\n# 標題😀 **bold**\r\n\r\n\(marker)\r\n"
                let heading = (source as NSString).range(of: "標題😀 **bold**")
                let strong = (source as NSString).range(of: "**bold**")
                let start = NSRange(location: 0, length: 1)
                for kind in [FileKind.markdown, .mdx] {
                    let full = parser.tokens(in: source, fileKind: kind)
                    XCTAssertFalse(full.contains { $0.kind == .frontmatter })
                    XCTAssertEqual(full.first { $0.kind == .headingText(level: 1) }?.range, heading)
                    XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: start), full)
                    let result = parser.visibleTokensAndFoldPlan(
                        in: source, fileKind: kind, visibleRange: start, selection: start
                    )
                    XCTAssertEqual(result.tokens, full)
                    XCTAssertEqual(result.foldPlan.regions.first { $0.kind == .strong }?.sourceRange, strong)
                }
            }
        }
    }

    func testFrontmatterClosingFenceAtEOF() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            for ending in ["\n", "\r\n", "\r"] {
                for trailing in ["", " \t"] {
                    let source = [marker, "title: 😀", "text: |", "  \(marker)", "  **bold**", marker + trailing]
                        .joined(separator: ending)
                    let block = NSRange(location: 0, length: source.utf16.count)
                    let key = (source as NSString).range(of: "title")
                    for kind in [FileKind.markdown, .mdx] {
                        let full = parser.tokens(in: source, fileKind: kind)
                        XCTAssertEqual(full.first { $0.kind == .frontmatter }?.range, block)
                        if marker == "---" {
                            XCTAssertEqual(full.first { $0.kind == .frontmatterKey }?.range, key)
                        }
                        XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: key), full)
                        let combined = parser.visibleTokensAndFoldPlan(
                            in: source, fileKind: kind, visibleRange: key, selection: key
                        )
                        XCTAssertEqual(combined.tokens, full)
                        XCTAssertTrue(combined.foldPlan.regions.isEmpty)
                    }
                }
            }
        }
    }

    func testPartialClosingFenceAtViewportEndIsNotEOF() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            let prefix = "\(marker)\ntitle: x\n\(marker)"
            let source = prefix + "x"
            for kind in [FileKind.markdown, .mdx] {
                let tokens = parser.tokens(
                    in: source, fileKind: kind, expandedVisibleRange: NSRange(location: 0, length: prefix.utf16.count)
                )
                XCTAssertFalse(tokens.contains { $0.kind == .frontmatter })
            }
        }
    }

    func testIndentedClosingFenceWaitsForAColumnZeroFence() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            let unclosed = "\(marker)\nvalue\n\t\(marker)\n"
            let closed = unclosed + "\(marker) \t\n"
            for (prefix, expected) in [(unclosed, nil), (closed, NSRange(location: 0, length: closed.utf16.count))] {
                let source = prefix + "\n# Heading\n"
                let start = NSRange(location: 0, length: 1)
                XCTAssertEqual(MarkdownFenceScanner.frontmatterRange(in: source), expected)
                for kind in [FileKind.markdown, .mdx] {
                    let full = parser.tokens(in: source, fileKind: kind)
                    let visible = parser.tokens(in: source, fileKind: kind, visibleRange: start)
                    XCTAssertEqual(full.first { $0.kind == .frontmatter }?.range, expected)
                    XCTAssertEqual(visible.first { $0.kind == .frontmatter }?.range, expected)
                }
            }
        }
    }
}
