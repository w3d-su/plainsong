@testable import MarkdownCore
import XCTest

/// Mac check of the audit's B1 fix: after three backticks the language list opened at once,
/// so Enter accepted its first language instead of reaching the code fence helper.
final class CompletionEngineFenceTriggerTests: XCTestCase {
    func testTypingExtendsFenceInfoOnlyForAnInfoCharacterAfterTheMarker() {
        XCTAssertTrue(CompletionEngine.typingExtendsFenceInfo(linePrefix: "```", typed: "s"))
        XCTAssertTrue(CompletionEngine.typingExtendsFenceInfo(linePrefix: "\t~~~py", typed: "t"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "``", typed: "`"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "```", typed: "`"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "~~~", typed: "~"))
        for prefix in ["````", "~~~~", "```sw`", "```s`w"] {
            XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: prefix, typed: "i"))
            XCTAssertTrue(completions(from: "\(prefix)i<caret>").isEmpty)
        }
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "```js", typed: " "))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "```js", typed: "\t"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "```js x", typed: "y"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "``", typed: "s"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "> ```", typed: "s"))
        XCTAssertFalse(CompletionEngine.typingExtendsFenceInfo(linePrefix: "```", typed: "sw"))
    }

    func testBareFenceStillListsEveryLanguageWhenAsked() {
        // Typing never opens this list; Control-Space still does.
        let results = completions(from: "```<caret>")
        XCTAssertTrue(results.contains { $0.label == "swift" })
        XCTAssertTrue(results.contains { $0.label == "mermaid" })
        XCTAssertEqual(results.first?.replacementRange, NSRange(location: 3, length: 0))
    }

    func testInfoCharacterNarrowsTheLanguageList() {
        let results = completions(from: "intro\n\n```sw<caret>")
        XCTAssertEqual(results.map(\.label), ["sw", "swift"])
        XCTAssertEqual(results.first?.replacementRange, NSRange(location: 10, length: 2))
    }

    func testExactLanguageAloneLeavesEnterForTheFenceHelper() {
        for language in CompletionEngine.languageIDs where language != "ts" && language != "js" {
            XCTAssertTrue(completions(from: "```\(language)<caret>").isEmpty, language)
        }
        XCTAssertTrue(completions(from: "```Swift<caret>").isEmpty)
        XCTAssertEqual(completions(from: "```TS<caret>").map(\.label), ["TS", "tsx"])
        XCTAssertEqual(completions(from: "```js<caret>").map(\.label), ["js", "json", "jsx"])
    }

    func testEnterKeepsTypedIdentifierEvenAfterUsingAnotherLanguage() {
        let workspace = CompletionWorkspace(recentlyUsedCompletionIDs: ["language:tsx", "language:css"])
        for query in ["c", "cs", "md", "m", "r", "d", "h", "ml", "tex", "ex", "py", "ts", "TS", "sW"] {
            let text = "```" + query
            let rows = CompletionEngine().complete(text: text, cursor: text.utf16.count, workspace: workspace)
            XCTAssertEqual(rows.first?.insertText, query, query)
            XCTAssertEqual(rows.filter { $0.insertText == query }.count, 1, query)
        }
        XCTAssertTrue(completions(from: "```custom-id<caret>").isEmpty)
    }

    func testCompletingNewFencePreservesFollowingMDXImportsAndHeadingSuffixes() throws {
        let prefix = "# ΟΣ 🙂\r\n  ```"
        let suffix = "\r\n```\r\n# ΟΣ\r\nimport Hidden from 'code'\r\n```\r\n# ος\r\nimport Card from 'ui'"
        let workspace = CompletionWorkspace(currentFilePath: "page.mdx", recentlyUsedCompletionIDs: ["language:jsx"])
        let query = prefix + "JS"
        let source = query + suffix
        let rows = CompletionEngine().complete(text: source, cursor: query.utf16.count, workspace: workspace)
        XCTAssertEqual(rows.map(\.label), ["JS", "jsx", "json"])
        let selected = try XCTUnwrap(rows.first { $0.label == "jsx" })
        XCTAssertEqual(selected.replacementRange, NSRange(location: prefix.utf16.count, length: 2))
        let completed = (source as NSString).replacingCharacters(
            in: selected.replacementRange,
            with: selected.insertText
        )
        let caret = NSRange(location: prefix.utf16.count + selected.insertText.utf16.count, length: 0)
        let edit = try XCTUnwrap(MarkdownEditing.apply(
            .insertNewline(fileKind: .mdx), to: completed, selection: caret, afterTypingFence: true
        ))
        let result = (completed as NSString).replacingCharacters(
            in: edit.replacementRange,
            with: edit.replacementString
        )
        XCTAssertEqual(result, prefix + "jsx\r\n  \r\n  ```" + suffix)
        let metadata = CompletionDocument(text: result, fileKind: .mdx)
        XCTAssertEqual(metadata.componentNames, ["Card"])
        XCTAssertEqual(metadata.headingAnchors, ["#ος", "#ος-1"])
    }

    private func completions(from marked: String) -> [Completion] {
        let cursor = (marked as NSString).range(of: "<caret>").location
        let text = marked.replacingOccurrences(of: "<caret>", with: "")
        return CompletionEngine().complete(text: text, cursor: cursor, workspace: .empty)
    }
}
