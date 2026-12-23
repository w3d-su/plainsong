import MarkdownCore
import XCTest

final class CompletionScalingTests: XCTestCase {
    func testInvalidImportsDoNotDiscardLaterNames() {
        let source = """
        import from 'incomplete'
        import  from 'empty'
        import { Broken from 'missing-brace'
        import type Props from 'types'
        import * as Tools from 'tools'
        import Card, * as Panels from 'cards'
        import { Card, lower as Tile, type Hidden } from 'more'
        """
        XCTAssertEqual(MDXImportParser.componentNames(in: source), ["Tools", "Card", "Panels", "Tile"])
    }

    func testCompactSingleLineImportsKeepOnlyValidComponentBindings() {
        let source = """
        import {Card}from 'ui'
        import Box,{ Item as Tile }from"./from"
        import * as Components from'./ui'
        import { from as Source, $helper as Good$ } from "module"
        import { Bad-Name } from 'invalid'
        import { Good as Bad-Local } from 'invalid'
        import { Bad-Export as Alias } from 'invalid'
        import NotClosed from 'unfinished
        import NoSeparatorfrom 'missing-token'
        import{}from 'ignored'
        import type { Hidden } from 'types'
        """
        let expected = ["Card", "Box", "Tile", "Components", "Source", "Good$"]
        XCTAssertEqual(MDXImportParser.componentNames(in: source), expected)
        XCTAssertEqual(CompletionDocument(text: source, fileKind: .mdx).componentNames, expected)
    }

    func testCompactTypeOnlyImportsDoNotSuggestComponents() {
        let source = """
        import type{Card}from'ui'
        import type{Item as Tile, Box}from"types"
        import type, { Button } from 'controls'
        import {type as Label}from'labels'
        """
        XCTAssertEqual(MDXImportParser.componentNames(in: source), ["Button", "Label"])
    }

    func testImportWithABrokenClauseSuggestsNothing() {
        for line in [
            "import Card, { Broken from 'ui'",
            "import Card, { Broken, from 'ui'",
            "import Card, { Broken } extra from 'ui'",
            "import { Broken } extra from 'ui'",
            "import * as Broken extra from 'ui'",
            "import Card { Broken } from 'ui'",
            "import { Broken, { Card } } from 'ui'",
            "import { \"open as Broken } from 'ui'",
            "import { * as Card } from 'ui'",
            "import Card, { Button, * as UI } from 'ui'",
            "import { , Card } from 'ui'",
            "import { Card,, } from 'ui'",
            "import \"bad\", { Card } from 'ui'",
            "import Card, * as Bad-Name from 'ui'",
            "import Card, * Panel from 'ui'",
            "import { Card, Item as } from 'ui'",
            "import { Card, Bad-Name } from 'ui'",
            "import { Card, 'quoted' } from 'ui'",
        ] {
            XCTAssertEqual(MDXImportParser.componentNames(in: line + "\nimport Real from 'ui'"), ["Real"], line)
        }
    }

    func testImportNeedsNoSpaceBeforeABraceOrStar() {
        let expectations: [(line: String, names: [String])] = [
            ("import{Card}from'ui'", ["Card"]),
            ("import{Card,Item as Tile}from\"ui\"", ["Card", "Tile"]),
            ("import* as UI from'ui'", ["UI"]),
            ("import*as UI from'ui'", ["UI"]),
            ("import Card,*as UI from'ui'", ["Card", "UI"]),
            ("import Card,{}from'ui'", ["Card"]),
            ("import{'*' as Star,lower,type Foo as Bar,Card,}from'ui'", ["Star", "Card"]),
            ("importCard from 'ui'", []),
            ("import'ui'", []),
            ("import('ui')", []),
            ("import.meta from 'ui'", []),
        ]
        for expectation in expectations {
            XCTAssertEqual(MDXImportParser.componentNames(in: expectation.line), expectation.names, expectation.line)
        }
    }

    func testDefaultBindingNamedTypeAllowsSpaceBeforeTheComma() {
        for line in [
            "import type , { Button } from 'controls'",
            "import type\t,{ Button }from'controls'",
            "import type , * as Button from 'controls'",
        ] {
            XCTAssertEqual(MDXImportParser.componentNames(in: line), ["Button"], line)
        }
        for line in ["import type * as Hidden from 'types'", "import type Hidden, { Card } from 'types'"] {
            XCTAssertEqual(MDXImportParser.componentNames(in: line), [], line)
        }
    }

    func testQuotedExportNamesMayContainImportSyntax() {
        for name in ["a from", "a } from", "a, b", "{", "from 'x'", "a \\\" from"] {
            for module in ["'ui'", "\"ui\""] {
                let line = "import { \"\(name)\" as Card, Tile } from \(module)"
                XCTAssertEqual(MDXImportParser.componentNames(in: line), ["Card", "Tile"], line)
            }
        }
        XCTAssertEqual(MDXImportParser.componentNames(in: "import { 'a from' as Card } from 'ui'"), ["Card"])
        XCTAssertEqual(MDXImportParser.componentNames(in: "import { \"Card\" } from 'ui'"), [])
    }

    func testImportLimitIncludesBlankLinesAndCountsCRLFOnce() {
        for newline in ["\n", "\r", "\r\n"] {
            let text = "\u{FEFF}import First from 'first'" + String(repeating: newline, count: 199)
                + "\timport { 中 as Last } from 'last'" + newline + "import Extra from 'extra'"
            XCTAssertEqual(MDXImportParser.componentNames(in: text), ["First", "Last"])
        }
    }

    func testFromInsideBracesAndTabsAreValidInSingleLineImports() {
        let text = "import\t{ from as From, A as B }\tfrom\t'ui/{icons}'\nimport\ttype\t{ C } from 'types'"
        XCTAssertEqual(MDXImportParser.componentNames(in: text), ["From", "B"])
    }

    func testImportExamplesAndFrontmatterAreNotComponents() {
        let text = """
        ---
        description: |
          import Hidden from 'hidden'
        ---
        ~~~js
        import Example from 'example'
        ~~~
        import Real from 'real'
        ```tsx
        import ExampleTwo from 'example'
        """
        XCTAssertEqual(MDXImportParser.componentNames(in: text), ["Real"])
    }

    func testLeadingBOMDoesNotExposeFencedExamples() {
        for marker in ["```", "~~~"] {
            let source = "\u{FEFF}   \(marker)js\r\nimport Fake from 'x'\r\n# Fake\r\n\(marker)\r\n" +
                "import Real from 'y'\r\n# Real"
            let document = CompletionDocument(text: source, fileKind: .mdx)
            XCTAssertEqual(document.componentNames, ["Real"])
            XCTAssertEqual(document.headingAnchors, ["#real"])
            XCTAssertEqual(MarkdownFenceScanner.openFence(in: source, before: 12)?.openingLineStart, 0)
        }
    }

    func testHeadingNULPreservesFollowingTextAndContextualLowercase() {
        let text = "# A\0B\n# ab\n# ΟΣ\0Α\n# ΟΣ\u{FFFD}Α"
        XCTAssertEqual(CompletionDocument(text: text, fileKind: .markdown).headingAnchors,
                       ["#ab", "#ab-1", "#οςα", "#οςα-1"])
    }

    func testCursorCannotSplitCRLF() {
        let text = "🙂\r\n#"
        XCTAssertTrue(complete(text, cursor: 3, workspace: .empty).isEmpty)
        XCTAssertFalse(complete(text, cursor: 4, workspace: .empty).isEmpty)
        XCTAssertFalse(complete("🙂\r", cursor: 3, workspace: .empty).isEmpty)
    }

    func testComponentQueryReplacesOnlyTypedUTF16Units() {
        let text = "import Panel from 'ui'\r\n🙂 <Pa"
        let result = complete(text, workspace: CompletionWorkspace(currentFilePath: "a.mdx", componentNames: ["Panel"]))
        XCTAssertEqual(result, [Completion(label: "Panel", insertText: "Panel", kind: .component,
                                           replacementRange: NSRange(location: text.utf16.count - 2, length: 2))])
    }

    func testLatePrefixAndRecentMatchesDisplaceEarlierFuzzyResults() {
        let paths = (0 ..< 200).reversed().map { "assets/post\($0).md" } +
            (0 ..< 80).reversed().map { "post\($0).md" }
        let workspace = CompletionWorkspace(
            markdownFilePaths: paths,
            imageFilePaths: ["post999.png", "post1.png"],
            recentlyUsedCompletionIDs: ["filePath:assets/post1.md", "imagePath:post999.png", "filePath:post75.md",
                                        "imagePath:post999.png"]
        )
        let source = "🙂 [page](./Po"
        let matches = complete(source, workspace: workspace)
        let labels = (0 ..< 80).map { "./post\($0).md" } + ["./post1.png"]
        let ordered = labels.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        XCTAssertEqual(matches.map(\.label), ["./post999.png", "./post75.md"] + ordered.prefix(48))
        XCTAssertTrue(matches.allSatisfy {
            $0.replacementRange == NSRange(location: source.utf16.count - 4, length: 4)
        })
        XCTAssertEqual(
            complete("![](./Po", workspace: workspace).map(\.id),
            ["imagePath:post999.png", "imagePath:post1.png"]
        )
    }

    func testTiesAtTheCapRetainTheOriginalSpellingAndSourceOrder() {
        let spellings = (0 ..< 110).map { $0.isMultiple(of: 2) ? "é.md" : "e\u{301}.md" }
        let workspace = CompletionWorkspace(markdownFilePaths: spellings, imageFilePaths: ["é.md"])
        let matches = complete("[doc](", workspace: workspace)
        XCTAssertEqual(matches.map { Array($0.insertText.utf8) }, spellings.prefix(50).map { Array($0.utf8) })
        XCTAssertTrue(matches.allSatisfy { $0.kind == .filePath })
    }

    func testNonPathIdentifiersRemainStableForRecentSuggestions() {
        let workspace = CompletionWorkspace(
            frontmatterKeys: ["other"],
            recentlyUsedCompletionIDs: ["frontmatterKey:other: "]
        )
        XCTAssertEqual(complete("---\n\n---", cursor: 4, workspace: workspace).first?.id, "frontmatterKey:other: ")
        XCTAssertEqual(complete("🙂 :sm", workspace: workspace).first?.id, "emoji:smile")
    }

    private func complete(_ text: String, cursor: Int? = nil, workspace: CompletionWorkspace) -> [Completion] {
        CompletionEngine().complete(text: text, cursor: cursor ?? text.utf16.count, workspace: workspace)
    }
}
