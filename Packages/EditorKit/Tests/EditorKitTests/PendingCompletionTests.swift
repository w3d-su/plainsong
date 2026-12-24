@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
final class PendingCompletionTests: XCTestCase {
    func testColonOnlyContinuesKnownLinkDestinations() {
        let closingKinds: [Completion.Kind?] = [nil, .emoji, .frontmatterKey, .component, .language, .snippet]
        for kind in closingKinds {
            XCTAssertFalse(EditorCompletionSupport.continuesCompletion(with: ":", kind: kind))
        }
        for kind in [Completion.Kind.filePath, .imagePath, .headingAnchor] {
            XCTAssertTrue(EditorCompletionSupport.continuesCompletion(with: ":", kind: kind))
        }
    }

    private func pendingLink() -> (CompletionProbeTextView, MarkdownTextViewCoordinator) {
        let textView = CompletionProbeTextView(frame: .zero)
        textView.text = "[link]()"
        textView.textSelection = NSRange(location: 7, length: 0)
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant("[link]()"),
            selection: .constant(textView.selectedRange())
        )
        coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["alpha.md", "test.md"]))
        textView.textDelegate = coordinator
        coordinator.completionRequest = EditorCompletionRequest(in: textView)
        coordinator.completionTask = Task { @MainActor in [] }
        return (textView, coordinator)
    }

    func testTypingWhileLinkCompletionsArePendingRequestsTheNewPrefix() async throws {
        let (textView, coordinator) = pendingLink()
        let pending = try XCTUnwrap(coordinator.completionTask)
        let previous = try XCTUnwrap(coordinator.completionRequest)
        XCTAssertFalse(textView.isCompletionActive)
        textView.insertText("a", replacementRange: textView.selectedRange())
        XCTAssertTrue(pending.isCancelled)
        let refresh = try XCTUnwrap(coordinator.completionRequest)
        XCTAssertFalse(refresh === previous)
        XCTAssertTrue(refresh.matches(textView))
        XCTAssertNil(coordinator.completionTask)
        XCTAssertNotNil(coordinator.completionTriggerTask)
        XCTAssertEqual(textView.text, "[link](a)")
        let result = await XCTWaiter.fulfillment(of: [textView.requestedCompletion], timeout: 2)
        XCTAssertEqual(result, .completed)
        let manager = textView.textContentManager
        let location = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: 8))
        let items = await coordinator.textView(textView, completionItemsAtLocation: location)
        let row = try XCTUnwrap(items?.first as? MarkdownCompletionItem)
        XCTAssertEqual(row.completion.replacementRange, NSRange(location: 7, length: 1))
        coordinator.textView(textView, insertCompletionItem: row)
        XCTAssertEqual(textView.text, "[link](alpha.md)")
    }

    func testDeclinedCompletionLeavesNoRequestForTheNextCharacter() async throws {
        let (textView, coordinator) = pendingLink()
        coordinator.requestCompletion(in: textView)
        let trigger = try XCTUnwrap(coordinator.completionTriggerTask)
        await trigger.value

        XCTAssertEqual(textView.requestCount, 1)
        XCTAssertFalse(textView.isCompletionActive)
        XCTAssertNil(coordinator.completionTriggerTask)
        XCTAssertNil(coordinator.completionRequest)
        textView.insertText("a", replacementRange: .notFound)
        XCTAssertEqual(textView.text, "[link](a)")
        XCTAssertNil(coordinator.completionTriggerTask)
    }

    func testCancelledOrMovedRequestDoesNotReopen() async {
        for moveCaret in [false, true] {
            let (textView, coordinator) = pendingLink()
            textView.requestedCompletion.isInverted = true
            if moveCaret {
                textView.textSelection = NSRange(location: 2, length: 0)
            } else {
                coordinator.completionTask?.cancel()
            }
            textView.insertText("a", replacementRange: textView.selectedRange())
            XCTAssertNil(coordinator.completionRequest)
            let result = await XCTWaiter.fulfillment(of: [textView.requestedCompletion], timeout: 0.1)
            XCTAssertEqual(result, .completed)
        }
    }

    func testUnownedPopupClosesOnCaretMovementOrOrdinaryInput() {
        for moveCaret in [false, true] {
            let (textView, coordinator) = pendingLink()
            textView.shouldDimissCompletionOnSelectionChange = false
            textView.showingSuggestions = true
            coordinator.invalidateCompletionItems()
            if moveCaret {
                textView.textSelection = NSRange(location: 2, length: 0)
            } else {
                textView.insertText("a", replacementRange: .notFound)
                XCTAssertEqual(textView.text, "[link](a)")
            }
            XCTAssertFalse(textView.isCompletionActive)
            XCTAssertNil(coordinator.completionTriggerTask)
            XCTAssertNil(coordinator.completionRequest)
        }
    }

    func testCancelledTriggerClosesOnlyItsOwnPopup() async throws {
        for superseded in [false, true] {
            let (textView, coordinator) = pendingLink()
            textView.showingSuggestions = true
            coordinator.requestCompletion(in: textView)
            let original = try XCTUnwrap(coordinator.completionTriggerTask)
            if superseded {
                coordinator.requestCompletion(in: textView)
            } else {
                original.cancel()
            }
            await original.value
            await coordinator.completionTriggerTask?.value
            XCTAssertTrue(original.isCancelled)
            XCTAssertEqual(textView.isCompletionActive, superseded)
            XCTAssertEqual(coordinator.completionRequest != nil, superseded)
            XCTAssertEqual(textView.requestCount, superseded ? 1 : 0)
        }
    }

    func testAbandonedPreflightCannotTriggerAnUnrelatedChange() {
        for useNativeInput in [false, true] {
            let (textView, coordinator) = pendingLink()
            coordinator.cancelCompletionRequest()
            textView.shouldDimissCompletionOnSelectionChange = false
            let range = CompletionSupportTests.insertionTextRange(in: textView)
            XCTAssertTrue(textView.shouldChangeText(in: range, replacementString: "/"))
            XCTAssertNil(coordinator.completionAfterEdit)
            if useNativeInput {
                textView.insertText("a", replacementRange: .notFound)
            } else {
                textView.replaceCharacters(in: range, with: "a")
            }
            XCTAssertEqual(textView.text, "[link](a)")
            XCTAssertNil(coordinator.completionAfterEdit)
            XCTAssertNil(coordinator.completionTriggerTask)
            XCTAssertNil(coordinator.completionRequest)
        }
    }
}
