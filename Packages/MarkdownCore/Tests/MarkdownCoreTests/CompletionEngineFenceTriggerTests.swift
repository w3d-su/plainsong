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
        XCTAssertEqual(results.map(\.label), ["swift"])
        XCTAssertEqual(results.first?.replacementRange, NSRange(location: 10, length: 2))
    }

    private func completions(from marked: String) -> [Completion] {
        let cursor = (marked as NSString).range(of: "<caret>").location
        let text = marked.replacingOccurrences(of: "<caret>", with: "")
        return CompletionEngine().complete(text: text, cursor: cursor, workspace: .empty)
    }
}
