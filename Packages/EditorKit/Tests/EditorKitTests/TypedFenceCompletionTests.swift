import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

@MainActor
final class TypedFenceCompletionTests: XCTestCase {
    private let prefix = "\u{FEFF}---\r\ntitle: 👋\r\n---\r\n  "
    private let suffix = "\r\n```\r\nexisting\r\n```"

    func testFirstInfoCharacterSkipsOnlyOneDocumentBOM() {
        let view = MarkdownSTTextView(frame: .zero)
        for (source, expected) in [
            ("\u{FEFF}  ```", true),
            ("\u{FEFF}\u{FEFF}  ```", false),
            ("👋\r\n\u{FEFF}  ```", false),
        ] {
            view.text = source
            view.textSelection = NSRange(location: source.utf16.count, length: 0)
            let trigger = EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: "s",
                emojiShortcodePrefixBeforeChange: nil,
                linePrefixBeforeChange: EditorCompletionSupport.linePrefixBeforeSelection(in: view),
                fileKind: .markdown
            )
            XCTAssertEqual(trigger, expected, source.debugDescription)
        }
    }

    func testRapidTypingAfterTheDocumentBOMOnlyOpensTheLatestRequest() async throws {
        let view = CompletionProbeTextView(frame: .zero)
        let opener = "\u{FEFF}  ```"
        view.text = opener
        view.textSelection = NSRange(location: opener.utf16.count, length: 0)
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(opener),
            selection: .constant(view.selectedRange())
        )
        view.textDelegate = coordinator
        let language = "Swif"
        var pending: Task<Void, Never>?
        for key in language {
            view.insertText(String(key), replacementRange: .notFound)
            if let pending {
                XCTAssertTrue(pending.isCancelled)
            }
            pending = try XCTUnwrap(coordinator.completionTriggerTask)
        }
        await pending?.value
        XCTAssertEqual(view.requestCount, 1)
        XCTAssertEqual(view.text, opener + language)
        view.insertText("t", replacementRange: .notFound)
        let exact = try XCTUnwrap(coordinator.completionTriggerTask)
        await exact.value
        XCTAssertEqual(view.requestCount, 1)
        XCTAssertNil(coordinator.completionRequest)
        XCTAssertEqual(view.text, opener + "Swift")
    }

    func testReturnKeepsSwAfterCancellingAndReopeningAtTheSameCaret() async throws {
        let (view, coordinator) = typeFence("sw")
        let first = try await suggestions(in: view, coordinator: coordinator)
        let stale = try XCTUnwrap(first.last)
        XCTAssertEqual(stale.id, "language:swift")
        coordinator.cancelCompletionRequest()
        coordinator.textView(view, insertCompletionItem: stale)
        let source = prefix + "```sw"
        XCTAssertEqual(view.text, source + suffix)

        let current = try await suggestions(in: view, coordinator: coordinator)
        XCTAssertEqual(current.map(\.id), ["language:sw", "language:swift"])
        let cancelled = Task { @MainActor in
            try await self.suggestions(in: view, coordinator: coordinator).map(\.id)
        }
        cancelled.cancel()
        let cancelledIDs = try await cancelled.value
        XCTAssertTrue(cancelledIDs.isEmpty)
        coordinator.textView(view, insertCompletionItem: stale)
        XCTAssertTrue(coordinator.completionRequest === current.first?.request)
        let list = STCompletionViewController()
        let window = STCompletionWindowController(list)
        window.delegate = view
        _ = list.view
        list.items = current
        list.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        withExtendedLifetime(window) { list.insertNewline(nil) }

        XCTAssertNil(coordinator.completionRequest)
        XCTAssertEqual(view.text, source + suffix)
        XCTAssertEqual(view.selectedRange(), NSRange(location: source.utf16.count, length: 0))
        assertEnterClosesNewFence(in: view, after: source)
        XCTAssertEqual(coordinator.recentCompletionIDs, ["language:ts", "language:swift"])
    }

    func testTypingSwiftDismissesPrefixSuggestionsAndFirstReturnClosesTheFence() async throws {
        let (view, coordinator) = typeFence("Sw")
        let rows = try await suggestions(in: view, coordinator: coordinator)
        XCTAssertEqual(rows.map(\.id), ["language:Sw", "language:swift"])
        for key in "ift" {
            view.insertText(String(key), replacementRange: .notFound)
        }
        let exact = try await suggestions(in: view, coordinator: coordinator)
        XCTAssertTrue(exact.isEmpty)
        XCTAssertNil(coordinator.completionRequest)
        try coordinator.textView(view, insertCompletionItem: XCTUnwrap(rows.last))
        assertEnterClosesNewFence(in: view, after: prefix + "```Swift")
        XCTAssertEqual(coordinator.recentCompletionIDs, ["language:ts", "language:swift"])
    }

    private func typeFence(_ language: String) -> (MarkdownSTTextView, MarkdownTextViewCoordinator) {
        let view = MarkdownSTTextView(frame: .zero)
        view.text = prefix + suffix
        view.textSelection = NSRange(location: prefix.utf16.count, length: 0)
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(prefix + suffix),
            selection: .constant(view.selectedRange())
        )
        coordinator.recentCompletionIDs = ["language:ts", "language:swift"]
        view.textDelegate = coordinator
        for key in "```" + language {
            view.insertText(String(key), replacementRange: .notFound)
        }
        return (view, coordinator)
    }

    private func suggestions(in view: MarkdownSTTextView, coordinator: MarkdownTextViewCoordinator) async throws
        -> [MarkdownCompletionItem]
    {
        let manager = view.textContentManager
        let location = try XCTUnwrap(manager.location(
            manager.documentRange.location, offsetBy: view.selectedRange().location
        ))
        let items = await coordinator.textView(view, completionItemsAtLocation: location)
        return try XCTUnwrap((items ?? []) as? [MarkdownCompletionItem])
    }

    private func assertEnterClosesNewFence(in view: MarkdownSTTextView, after opener: String) {
        view.insertNewline(nil)
        let inside = opener + "\r\n  "
        XCTAssertEqual(view.text, inside + "\r\n  ```" + suffix)
        XCTAssertEqual(view.selectedRange(), NSRange(location: inside.utf16.count, length: 0))
    }
}
