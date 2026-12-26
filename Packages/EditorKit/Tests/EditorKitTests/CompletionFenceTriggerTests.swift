@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

/// Mac check of the audit's B1 fix: the third backtick opened the language list, so Enter
/// accepted its first language instead of reaching the code fence helper.
@MainActor
final class CompletionFenceTriggerTests: XCTestCase {
    func testFenceLanguageListWaitsForTheFirstInfoCharacter() {
        func triggers(_ typed: String, after linePrefix: String?) -> Bool {
            EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: typed,
                emojiShortcodePrefixBeforeChange: nil,
                linePrefixBeforeChange: linePrefix,
                fileKind: .markdown
            )
        }

        XCTAssertFalse(triggers("`", after: "``"))
        XCTAssertFalse(triggers("`", after: "```"))
        XCTAssertFalse(triggers("~", after: "~~"))
        XCTAssertTrue(triggers("s", after: "```"))
        XCTAssertTrue(triggers("w", after: "```s"))
        XCTAssertTrue(triggers("p", after: "  ~~~"))
        XCTAssertTrue(triggers("+", after: "```c"))
        XCTAssertFalse(triggers(":", after: "```swift"))
        XCTAssertFalse(triggers(" ", after: "```js"))
        XCTAssertFalse(triggers("t", after: "```js "))
        XCTAssertFalse(triggers("s", after: "text ```"))
        XCTAssertFalse(triggers("s", after: "``"))
        XCTAssertFalse(triggers("s", after: nil))
    }

    func testNonInfoCharactersSkipReadingTheLinePrefix() {
        func unexpectedPrefix() -> String? {
            XCTFail("Should not read the line prefix")
            return nil
        }
        for key in [" ", "\t", "\n", "\r", "\u{2028}", "`", "~"] {
            XCTAssertFalse(EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: key,
                emojiShortcodePrefixBeforeChange: nil,
                linePrefixBeforeChange: unexpectedPrefix(),
                fileKind: .markdown
            ))
        }
    }

    private let existingBlock = "\n```\ncode\n```"

    private func typeFence(_ language: String) -> (MarkdownSTTextView, MarkdownTextViewCoordinator) {
        let textView = MarkdownSTTextView(frame: .zero)
        textView.text = existingBlock
        textView.textSelection = NSRange(location: 0, length: 0)
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(existingBlock),
            selection: .constant(textView.selectedRange())
        )
        textView.textDelegate = coordinator
        for key in "```" + language {
            textView.insertText(String(key), replacementRange: textView.selectedRange())
        }
        return (textView, coordinator)
    }

    func testNewlyTypedFenceBeforeBareBlockIsForgottenAfterMovingTheCaret() {
        let (textView, coordinator) = typeFence("js")
        withExtendedLifetime(coordinator) {
            XCTAssertTrue(textView.typedFenceOpener.ends(at: textView.selectedRange()))
            textView.textSelection = NSRange(location: 0, length: 0)
            textView.textSelection = NSRange(location: 5, length: 0)
            XCTAssertFalse(textView.typedFenceOpener.ends(at: textView.selectedRange()))
            textView.insertText("\n", replacementRange: textView.selectedRange())
            XCTAssertEqual(textView.text, "```js\n" + existingBlock)
        }
    }

    private func languageRows(in textView: MarkdownSTTextView, coordinator: MarkdownTextViewCoordinator) async throws
        -> [MarkdownCompletionItem]
    {
        let location = try XCTUnwrap(textView.textContentManager.location(
            textView.textContentManager.documentRange.location, offsetBy: textView.selectedRange().location
        ))
        let items = await coordinator.textView(textView, completionItemsAtLocation: location)
        return try XCTUnwrap(items as? [MarkdownCompletionItem])
    }

    func testKeepingTypedLanguageDiscardsAlternativesWithoutLosingNewOpener() async throws {
        let (textView, coordinator) = typeFence("TS")
        coordinator.recentCompletionIDs = ["language:tsx"]
        let rows = try await languageRows(in: textView, coordinator: coordinator)
        XCTAssertEqual(rows.map(\.id), ["language:TS", "language:tsx"])
        try coordinator.textView(textView, insertCompletionItem: XCTUnwrap(rows.first))
        XCTAssertNil(coordinator.completionRequest)
        try coordinator.textView(textView, insertCompletionItem: XCTUnwrap(rows.last))
        XCTAssertEqual(textView.text, "```TS" + existingBlock)
        XCTAssertEqual(coordinator.recentCompletionIDs, ["language:tsx"])
        XCTAssertTrue(textView.typedFenceOpener.ends(at: textView.selectedRange()))
        textView.insertText("\n", replacementRange: textView.selectedRange())
        XCTAssertEqual(textView.text, "```TS\n\n```" + existingBlock)
    }

    func testChoosingAnAlternativeKeepsTheNewOpenerAboveAnExistingBlock() async throws {
        let (textView, coordinator) = typeFence("sw")
        let rows = try await languageRows(in: textView, coordinator: coordinator)
        let swift = try XCTUnwrap(rows.first { $0.id == "language:swift" })
        coordinator.textView(textView, insertCompletionItem: swift)
        XCTAssertEqual(coordinator.recentCompletionIDs, ["language:swift"])
        XCTAssertTrue(textView.typedFenceOpener.ends(at: textView.selectedRange()))
        textView.insertText("\n", replacementRange: textView.selectedRange())
        XCTAssertEqual(textView.text, "```swift\n\n```" + existingBlock)
    }

    func testLongerFenceOffersLanguagesAfterItsWholeMarker() async throws {
        let (textView, coordinator) = typeFence("`sw")
        let rows = try await languageRows(in: textView, coordinator: coordinator)
        XCTAssertEqual(rows.map(\.id), ["language:sw", "language:swift"])
        try coordinator.textView(textView, insertCompletionItem: XCTUnwrap(rows.last))
        XCTAssertEqual(textView.text, "````swift" + existingBlock)
    }

    func testTypingInlineCodeAtLineStartRequestsNoCompletion() {
        for (prefix, requests) in [("```foo`", false), ("```foo`ba", false), ("~~~foo`", true), ("````fo", true)] {
            let textView = CompletionProbeTextView(frame: .zero)
            textView.text = prefix
            textView.textSelection = NSRange(location: prefix.utf16.count, length: 0)
            let coordinator = CompletionSupportTests.makeCoordinator(fileKind: .markdown, textView: textView)
            textView.textDelegate = coordinator
            textView.insertText("r", replacementRange: textView.selectedRange())
            XCTAssertEqual(textView.text, prefix + "r")
            XCTAssertEqual(coordinator.completionTriggerTask != nil, requests, prefix)
            coordinator.cancelCompletionRequest()
        }
    }

    func testFenceOnlyPrefixSkipsOrdinaryTextAndPreservesBoundaries() {
        let view = STTextView(frame: .zero)
        let ticks = String(repeating: "\u{60}", count: 3)
        let longest = ticks + String(repeating: "x", count: 61)
        for (source, expected) in [
            ("", nil as String?), ("   ", nil), ("a regular line", nil), ("中😀", nil),
            ("\t\t", nil), ("~~", nil), ("~~~", "~~~"), ("\t~x~", nil),
            ("x" + ticks, nil), ("x\r\n  " + ticks, "  " + ticks),
            ("\u{FEFF}\t~~~sw", "\t~~~sw"), ("a\n\u{FEFF}~~~", nil),
            ("\u{FEFF}\u{FEFF}~~~", nil), (longest, longest), (longest + "x", nil),
        ] {
            view.text = source
            let range = NSRange(location: source.utf16.count, length: 0)
            let prefix = EditorCompletionSupport.linePrefixBeforeSelection(
                in: view, selection: range, requiringFence: true
            )
            XCTAssertEqual(prefix, expected, source)
        }
    }

    func testLinePrefixBeforeSelectionStopsAtLineStartAndStaysBounded() {
        let textView = STTextView(frame: .zero)
        textView.text = "intro\r\n  ```sw"
        textView.textSelection = NSRange(location: (textView.text ?? "").utf16.count, length: 0)
        XCTAssertEqual(EditorCompletionSupport.linePrefixBeforeSelection(in: textView), "  ```sw")

        textView.text = "```"
        textView.textSelection = NSRange(location: 3, length: 0)
        XCTAssertEqual(EditorCompletionSupport.linePrefixBeforeSelection(in: textView), "```")

        let longest = String(repeating: "x", count: 64)
        textView.text = "a\n" + longest
        textView.textSelection = NSRange(location: (textView.text ?? "").utf16.count, length: 0)
        XCTAssertEqual(EditorCompletionSupport.linePrefixBeforeSelection(in: textView, limit: 64), longest)

        textView.text = longest + "x"
        textView.textSelection = NSRange(location: (textView.text ?? "").utf16.count, length: 0)
        XCTAssertNil(EditorCompletionSupport.linePrefixBeforeSelection(in: textView, limit: 64))
    }
}
