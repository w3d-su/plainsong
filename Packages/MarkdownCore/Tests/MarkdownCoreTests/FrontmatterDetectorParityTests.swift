import Foundation
@testable import MarkdownCore
import XCTest

/// The math insertion guard and frontmatter key completion read the leading block that
/// `MarkdownFenceScanner.frontmatter(in:)` reads. WorkspaceKit's sibling key scraping has
/// the same table in `CompletionWorkspaceFrontmatterKeyTests`.
final class FrontmatterDetectorParityTests: XCTestCase {
    private struct Case {
        let name: String
        /// The caret sits after a partial key `ti`, on a content line of the block.
        let source: String
        let format: MarkdownFrontmatter.Format?
        /// The text of `contentRange` when the block closes.
        let content: String?

        init(_ name: String, _ source: String, _ format: MarkdownFrontmatter.Format?, content: String? = nil) {
            self.name = name
            self.source = source
            self.format = format
            self.content = content
        }
    }

    private static let cases: [Case] = [
        Case("LF", "---\nkey: 1\nti<caret>\n---\nbody", .yaml, content: "key: 1\nti\n"),
        Case("non-ASCII content", "---\n標題: 😀\nti<caret>\n---\n本文", .yaml, content: "標題: 😀\nti\n"),
        Case("CRLF", "---\r\nkey: 1\r\nti<caret>\r\n---\r\nbody", .yaml, content: "key: 1\r\nti\r\n"),
        Case("CR only", "---\rkey: 1\rti<caret>\r---\rbody", .yaml, content: "key: 1\rti\r"),
        Case("trailing padding", "--- \t\nkey: 1\nti<caret>\n---\t \nbody", .yaml, content: "key: 1\nti\n"),
        Case("leading BOM", "\u{FEFF}---\nkey: 1\nti<caret>\n---\nbody", .yaml, content: "key: 1\nti\n"),
        Case("closer at EOF", "---\nkey: 1\nti<caret>\n---", .yaml, content: "key: 1\nti\n"),
        Case("padded closer at EOF", "---\r\nkey: 1\r\nti<caret>\r\n--- ", .yaml, content: "key: 1\r\nti\r\n"),
        Case(
            "indented closer, then a closer",
            "---\nkey: 1\n  ---\nti<caret>\n---\nbody",
            .yaml,
            content: "key: 1\n  ---\nti\n"
        ),
        Case("TOML", "+++\nkey = 1\nti<caret>\n+++\nbody", .toml, content: "key = 1\nti\n"),
        Case("TOML closer at EOF", "+++\r\nkey = 1\r\nti<caret>\r\n+++", .toml, content: "key = 1\r\nti\r\n"),
        Case("space-indented opener", "  ---\nkey: 1\nti<caret>\n---\nbody", nil),
        Case("tab-indented opener", "\t---\nkey: 1\nti<caret>\n---\nbody", nil),
        Case("indented opener after a BOM", "\u{FEFF} ---\nkey: 1\nti<caret>\n---\nbody", nil),
        Case("two BOMs", "\u{FEFF}\u{FEFF}---\nkey: 1\nti<caret>\n---\nbody", nil),
        Case("only an indented closer", "---\nkey: 1\nti<caret>\n  ---\nbody", nil),
        Case("unclosed", "---\nkey: 1\nti<caret>\n", nil),
        Case("YAML document end marker", "---\nkey: 1\nti<caret>\n...\nbody", nil),
        Case("four dashes", "----\nkey: 1\nti<caret>\n----\nbody", nil),
        Case("text after the opener", "--- x\nkey: 1\nti<caret>\n---\nbody", nil),
        Case("text after the closer", "---\nkey: 1\nti<caret>\n--- x\nbody", nil),
        Case("TOML opener, YAML closer", "+++\nkey = 1\nti<caret>\n---\nbody", nil),
        Case("YAML opener, TOML closer", "---\nkey: 1\nti<caret>\n+++\nbody", nil),
        Case("not on the first line", "intro\n---\nkey: 1\nti<caret>\n---\nbody", nil),
    ]

    func testScannerReadsEachCase() {
        for testCase in Self.cases {
            let (text, _) = Self.split(testCase.source)
            let frontmatter = MarkdownFenceScanner.frontmatter(in: text)
            XCTAssertEqual(
                MarkdownFenceScanner.frontmatter(in: NSMutableString(string: text) as String),
                frontmatter,
                "\(testCase.name) [bridged]"
            )
            MarkdownFenceScannerTests.withUTF16Units(of: text) { units in
                XCTAssertEqual(MarkdownFenceScanner.frontmatter(in: units), frontmatter, "\(testCase.name) [utf16]")
            }

            XCTAssertEqual(frontmatter?.format, testCase.format, testCase.name)
            XCTAssertEqual(Frontmatter.bodyStart(in: text)?.utf16Offset, frontmatter?.range.length, testCase.name)
            XCTAssertEqual(Frontmatter.parse(Frontmatter.determiningPrefix(of: text)), Frontmatter.parse(text),
                           testCase.name)
            if let content = testCase.content {
                XCTAssertEqual(Frontmatter.parse(text).block?.rawYAML, content, testCase.name)
            }
            XCTAssertEqual(frontmatter?.range, MarkdownFenceScanner.frontmatterRange(in: text), testCase.name)
            XCTAssertEqual(
                frontmatter.map { (text as NSString).substring(with: $0.contentRange) },
                testCase.content,
                testCase.name
            )
        }
    }

    /// The offsets `closedFrontmatterEnd` returns for the same documents in
    /// `preview-src/test/frontmatter.test.ts`.
    func testBlockEndMatchesThePreview() {
        let ends: [(String, Int?)] = [
            ("---\ntitle: a\n---\nbody", 17),
            ("---\r\ntitle: a\r\n---\r\nbody", 20),
            ("---\rtitle: a\r---\rbody", 17),
            ("--- \t\ntitle: a\n---\t \nbody", 21),
            ("\u{FEFF}---\ntitle: a\n---\nbody", 18),
            ("---\ntitle: a\n---", 16),
            ("---\r\ntitle: a\r\n--- ", 19),
            ("---\n標題: 😀\n---\nbody", 15),
            ("---\n---\nbody", 8),
            ("---\r\n---\r\nbody", 10),
            ("---\n---", 7),
            ("---\ntitle: a\n  ---\nmore: b\n---\nbody", 31),
            ("  ---\ntitle: a\n---\nbody", nil),
            ("---\ntitle: a\n  ---\nbody", nil),
            ("---\ntitle: a\n...\nbody", nil),
        ]
        for (source, end) in ends {
            XCTAssertEqual(
                MarkdownFenceScanner.frontmatter(in: source).map { NSMaxRange($0.range) },
                end,
                source.debugDescription
            )
        }
    }

    func testMathInsertionIsRefusedExactlyInsideTheBlock() {
        for testCase in Self.cases {
            let (text, caret) = Self.split(testCase.source)
            for display in [false, true] {
                let verdict = MathInsertionContext.evaluate(
                    in: text,
                    selection: NSRange(location: caret, length: 0),
                    fileKind: .markdown,
                    display: display
                )
                XCTAssertEqual(
                    verdict,
                    testCase.format == nil ? .allowed : .refused,
                    "\(testCase.name), display: \(display)"
                )
            }
        }
    }

    func testMathInsertionResumesAfterTheClosingLine() {
        assertNoMathEditBoth(from: "+++\na = 1\n+++<caret>\nbody")
        assertNoMathEditBoth(from: "\u{FEFF}---\na: 1\n---<caret>")
        assertMathEdit(.insertInlineMath, from: "+++\na = 1\n+++\n<caret>body", to: "+++\na = 1\n+++\n$[[x]]$body")
        assertMathEdit(.insertInlineMath, from: "---\ra: 1\r---\r<caret>body", to: "---\ra: 1\r---\r$[[x]]$body")
        // The fence scan continues on the line after the closing fence.
        assertNoMathEditBoth(from: "---\r\na: 1\r\n--- \r\n```\r\ncode <caret>\r\n```\r\n")
    }

    func testFrontmatterKeyCompletionIsOfferedExactlyInsideAYAMLBlock() {
        for testCase in Self.cases {
            let (text, caret) = Self.split(testCase.source)
            let results = CompletionEngine().complete(text: text, cursor: caret, workspace: CompletionWorkspace())
            let keys = results.filter { $0.kind == .frontmatterKey }

            if testCase.format == .yaml {
                XCTAssertEqual(keys.first?.label, "title", testCase.name)
                XCTAssertEqual(keys.first?.replacementRange, NSRange(location: caret - 2, length: 2), testCase.name)
            } else {
                XCTAssertTrue(keys.isEmpty, testCase.name)
            }
        }
    }

    func testFrontmatterKeyCompletionSkipsTheFenceLines() {
        let workspace = CompletionWorkspace(frontmatterKeys: ["layout"])
        for source in [
            "--- <caret>\nti\n---\nbody",
            "---\rti\r--<caret>-\rbody",
            "\u{FEFF}---\nti\n<caret>---",
            "---\nti\n---\n<caret>",
        ] {
            let (text, caret) = Self.split(source)
            let results = CompletionEngine().complete(text: text, cursor: caret, workspace: workspace)
            XCTAssertFalse(results.contains { $0.kind == .frontmatterKey }, source.debugDescription)
        }
    }

    /// A block with no content lines: neither fence line gets key completion or math,
    /// and the line after the closer does.
    func testEmptyBlock() {
        for source in ["---\n---\nbody", "---\r\n---\r\nbody", "\u{FEFF}+++\r+++\rbody", "---\n--- "] {
            guard let frontmatter = MarkdownFenceScanner.frontmatter(in: source) else {
                XCTFail("no block in \(source.debugDescription)")
                continue
            }
            XCTAssertEqual(frontmatter.contentRange.length, 0, source.debugDescription)

            // Both ends of the opening line, and the start and end of the closing line.
            let closerStart = frontmatter.contentRange.location
            let closerEnd = MarkdownTextEditingSupport.line(containing: closerStart, in: source).endLocation
            for caret in [0, closerStart - 1, closerStart, closerEnd] {
                let context = "\(source.debugDescription) at \(caret)"
                let results = CompletionEngine().complete(text: source, cursor: caret, workspace: CompletionWorkspace())
                XCTAssertFalse(results.contains { $0.kind == .frontmatterKey }, context)
                for display in [false, true] {
                    let verdict = MathInsertionContext.evaluate(
                        in: source,
                        selection: NSRange(location: caret, length: 0),
                        fileKind: .markdown,
                        display: display
                    )
                    XCTAssertEqual(verdict, .refused, "\(context), display: \(display)")
                }
            }
            let body = (source as NSString).range(of: "body").location
            if body != NSNotFound {
                let verdict = MathInsertionContext.evaluate(
                    in: source,
                    selection: NSRange(location: body, length: 0),
                    fileKind: .markdown,
                    display: false
                )
                XCTAssertEqual(verdict, .allowed, source.debugDescription)
            }
        }
    }

    private static func split(_ source: String) -> (text: String, caret: Int) {
        guard let marker = source.range(of: "<caret>") else {
            return (source, 0)
        }
        var text = source
        text.removeSubrange(marker)
        return (text, source[..<marker.lowerBound].utf16.count)
    }
}
