@testable import MarkdownCore
import XCTest

final class CompletionFenceIntegrationTests: XCTestCase {
    func testFirstLineBOMStaysOutsideTheLanguageReplacement() throws {
        let engine = CompletionEngine()
        let marker = "\u{FEFF}  ```"
        let query = marker + "sw"
        let suffix = "\r\nlet value = 1\r\n```"
        let rows = engine.complete(text: query + suffix, cursor: query.utf16.count, workspace: .empty)
        XCTAssertEqual(rows.map(\.label), ["sw", "swift"])
        let alternative = try XCTUnwrap(rows.last)
        let replaced = ((query + suffix) as NSString).replacingCharacters(
            in: alternative.replacementRange, with: alternative.insertText
        )
        XCTAssertEqual(replaced, marker + "swift" + suffix)
        for prefix in ["\u{FEFF}", "👋\r\n"] {
            let text = prefix + query
            XCTAssertTrue(engine.complete(text: text, cursor: text.utf16.count, workspace: .empty).isEmpty)
        }
    }

    func testEnterPreservesIndentationAfterExactlyOneOptionalDocumentBOM() {
        for (start, shouldClose) in [("", true), ("\u{FEFF}", true), ("\u{FEFF}\u{FEFF}", false)] {
            let opener = start + "  ```Swift"
            let source = opener + "\r\n```\r\nexisting\r\n```"
            let caret = NSRange(location: opener.utf16.count, length: 0)
            let expected = MarkdownEditResult(
                replacementRange: caret,
                replacementString: "\r\n  \r\n  ```",
                newSelection: NSRange(location: caret.location + 4, length: 0)
            )
            let edit = CodeFenceEditing.handleEnter(in: source, selection: caret, afterTypingFence: true)
            XCTAssertEqual(edit, shouldClose ? expected : nil, start.debugDescription)
        }
    }

    func testTypedLanguageOccupiesOneOfFiftyRowsEvenWithoutACatalogMatch() {
        let range = NSRange(location: 7, length: 2)
        let context = CompletionContext(source: .language, query: "Sw", replacementRange: range)
        let alternatives = (0 ... 60).map { "sw\($0)" }
        for catalog in [alternatives, alternatives + ["sw"]] {
            var ranking = CompletionRanking(context: context, recentIDs: ["language:sw", "language:sw60"])
            ranking.add(catalog, kind: .language)
            let rows = ranking.languages(keeping: context.query)

            XCTAssertEqual(rows.map(\.label), ["Sw", "sw60"] + alternatives.prefix(48))
            XCTAssertEqual(rows.first?.insertText, "Sw")
            XCTAssertTrue(rows.allSatisfy { $0.replacementRange == range })
        }
    }

    func testFenceExampleInYAMLDoesNotOfferLanguagesButFollowingFenceDoes() {
        let example = "\u{FEFF}---\r\nnote: |\r\n  ```sw"
        let query = example + "\r\n---\r\n🙂\r\n  ```sw"
        let source = query + "\r\n"
        let engine = CompletionEngine()
        XCTAssertTrue(engine.complete(text: source, cursor: example.utf16.count, workspace: .empty).isEmpty)

        let rows = engine.complete(text: source, cursor: query.utf16.count, workspace: .empty)
        XCTAssertEqual(rows.map(\.label), ["sw", "swift"])
        XCTAssertEqual(rows.last?.replacementRange, NSRange(location: query.utf16.count - 2, length: 2))
    }
}
