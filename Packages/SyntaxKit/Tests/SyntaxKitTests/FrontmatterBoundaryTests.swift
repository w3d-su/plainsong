import Foundation
import MarkdownCore
@testable import SyntaxKit
import XCTest

/// Frontmatter at the edges of a document: a retained U+FEFF before the opener, an empty
/// or long block ending at EOF, padded or indented fences at EOF, and TOML bodies.
final class FrontmatterBoundaryTests: XCTestCase {
    func testColumnZeroFrontmatterAfterRetainedBOMMatchesFullParse() throws {
        let parser = try MarkdownSyntaxParser()
        let blocks = [
            "\u{FEFF}---\ntitle: x\n---\n",
            "\u{FEFF}---\nnote: |\n  ```\n---\n",
            "\u{FEFF}+++\r\ntitle = 1\r\n+++ \t\r\n",
        ]
        for block in blocks {
            let source = block + "\n# Heading\n"
            let blockLength = block.utf16.count
            let body = NSRange(location: 4, length: 4)
            XCTAssertEqual(MarkdownFenceScanner.frontmatterRange(in: source), NSRange(location: 0, length: blockLength))
            for kind in [FileKind.markdown, .mdx] {
                let full = parser.tokens(in: source, fileKind: kind)
                XCTAssertEqual(
                    full.first { $0.kind == .frontmatter }?.range,
                    NSRange(location: 1, length: blockLength - 1),
                    block.debugDescription
                )
                XCTAssertFalse(full.contains { $0.kind == .codeBlock }, block.debugDescription)
                XCTAssertEqual(full.first { $0.kind == .headingText(level: 1) }?.range.location, blockLength + 3)
                let range = MarkdownSyntaxParser.visibleHighlightRange(in: source, requestedRange: body)
                XCTAssertEqual(range.location, 0, block.debugDescription)
                XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: body), full)
                XCTAssertEqual(
                    parser.visibleTokensAndFoldPlan(in: source, fileKind: kind, visibleRange: body, selection: body)
                        .tokens,
                    full
                )
            }
        }
    }

    func testFrontmatterAtEOFAfterRetainedBOM() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            for trailing in ["", " \t"] {
                let source = "\u{FEFF}\(marker)\ntitle: x\n\(marker)\(trailing)"
                let key = (source as NSString).range(of: "title")
                for kind in [FileKind.markdown, .mdx] {
                    let full = parser.tokens(in: source, fileKind: kind)
                    XCTAssertEqual(
                        full.first { $0.kind == .frontmatter }?.range,
                        NSRange(location: 1, length: source.utf16.count - 1),
                        source.debugDescription
                    )
                    XCTAssertEqual(full.first { $0.kind == .frontmatterKey }?.range, marker == "---" ? key : nil)
                    XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: key), full)
                }
            }
        }
    }

    func testEmptyFrontmatterAndPaddedOpenerAtEOF() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            for source in ["\(marker)\n\(marker)", "\(marker)\r\n\(marker) ", "\(marker) \t\ntitle: x\n\(marker)"] {
                let start = NSRange(location: 0, length: 1)
                for kind in [FileKind.markdown, .mdx] {
                    let full = parser.tokens(in: source, fileKind: kind)
                    XCTAssertEqual(
                        full.first { $0.kind == .frontmatter }?.range,
                        NSRange(location: 0, length: source.utf16.count),
                        source.debugDescription
                    )
                    XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: start), full)
                }
            }
        }
    }

    func testIndentedCloserAtEOFLeavesFrontmatterUnclosed() throws {
        let parser = try MarkdownSyntaxParser()
        for marker in ["---", "+++"] {
            for closer in ["  \(marker)", "\t\(marker) "] {
                let source = "\(marker)\ntitle: x\n\(closer)"
                let key = (source as NSString).range(of: "title")
                XCTAssertNil(MarkdownFenceScanner.frontmatterRange(in: source))
                for kind in [FileKind.markdown, .mdx] {
                    let full = parser.tokens(in: source, fileKind: kind)
                    XCTAssertFalse(full.contains { $0.kind == .frontmatter }, source.debugDescription)
                    XCTAssertEqual(parser.tokens(in: source, fileKind: kind, visibleRange: key), full)
                }
            }
        }
    }

    func testLongFrontmatterAtEOFWithSmallViewport() throws {
        let parser = try MarkdownSyntaxParser()
        let lines = (0 ..< 1000).map { "key\($0): value 上😀" }
        for ending in ["\n", "\r"] {
            let source = "---" + ending + lines.joined(separator: ending) + ending + "---"
            XCTAssertGreaterThan(source.utf16.count, 8192)
            let last = (source as NSString).range(of: "key999")
            let block = NSRange(location: 0, length: source.utf16.count)
            let full = parser.tokens(in: source, fileKind: .markdown)
            XCTAssertEqual(full.first { $0.kind == .frontmatter }?.range, block)
            XCTAssertEqual(MarkdownSyntaxParser.visibleHighlightRange(in: source, requestedRange: last).location, 0)
            for kind in [FileKind.markdown, .mdx] {
                let visible = parser.tokens(in: source, fileKind: kind, visibleRange: last)
                XCTAssertEqual(visible.first { $0.kind == .frontmatter }?.range, block)
                XCTAssertTrue(visible.contains { $0.kind == .frontmatterKey && $0.range == last })
            }
        }
    }

    func testTOMLFrontmatterHasNoYAMLKeys() throws {
        let parser = try MarkdownSyntaxParser()
        for suffix in ["\n\nbody\n", ""] {
            let source = "+++\nnote = \"a: b\"\n+++" + suffix
            for kind in [FileKind.markdown, .mdx] {
                let tokens = parser.tokens(in: source, fileKind: kind)
                XCTAssertTrue(tokens.contains { $0.kind == .frontmatter }, source.debugDescription)
                XCTAssertFalse(tokens.contains { $0.kind == .frontmatterKey }, source.debugDescription)
            }
        }
    }
}
