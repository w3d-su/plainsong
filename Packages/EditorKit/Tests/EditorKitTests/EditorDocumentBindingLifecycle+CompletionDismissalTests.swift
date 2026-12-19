import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
extension EditorDocumentBindingLifecycleTests {
    func testCompletionCancellationClosesVisibleListWithoutAReplacement() async throws {
        let fixture = try await openCompletions()
        defer { closeCompletions(fixture) }
        let coordinator = fixture.coordinator
        let textView = fixture.textView
        coordinator.updateCompletionWorkspace(CompletionWorkspace(
            markdownFilePaths: (0 ..< 10000).map { "post-\($0).md" }
        ))
        let cancellation = Task { @MainActor in
            try XCTUnwrap(coordinator.completionTask).cancel()
        }
        let results = await coordinator.textView(
            textView, completionItemsAtLocation: textView.textContentManager.documentRange.endLocation
        )
        try await cancellation.value
        XCTAssertNil(results)
        XCTAssertNil(coordinator.completionRequest)
        XCTAssertFalse(textView.isCompletionActive)
    }

    func testCompletionDroppedByTextViewDoesNotTriggerOnTheNextLetter() async throws {
        let textView = DroppingCompletionTextView(frame: .zero)
        let source = "[link](p"
        textView.text = source
        textView.textSelection = NSRange(location: source.utf16.count, length: 0)
        let coordinator = MarkdownTextViewCoordinator(text: .constant(source), selection: .constant(nil))
        coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["post.md"]))
        textView.textDelegate = coordinator
        coordinator.requestCompletion(afterApplyingChangeIn: textView)
        let trigger = try XCTUnwrap(coordinator.completionTriggerTask)
        await trigger.value
        XCTAssertEqual(textView.attempts, 1)
        XCTAssertNil(coordinator.completionTriggerTask)
        XCTAssertNil(coordinator.completionRequest)
        textView.insertText("o", replacementRange: .notFound)
        XCTAssertNil(coordinator.completionTriggerTask)
        XCTAssertEqual(Self.text(in: textView), "[link](po")
    }

    func testCompletionWithoutNativeInsertionPointEndsTheSession() async throws {
        let fixture = try await openCompletions()
        defer { closeCompletions(fixture) }
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        textView.textSelection = NSRange(location: 7, length: 1)
        coordinator.requestCompletion(afterApplyingChangeIn: textView)
        let trigger = try XCTUnwrap(coordinator.completionTriggerTask)
        await trigger.value
        XCTAssertNil(coordinator.completionTriggerTask)
        XCTAssertNil(coordinator.completionRequest)
        XCTAssertFalse(textView.isCompletionActive)
    }

    func testCompletionResigningFocusToAnotherFieldClosesAndCancels() async throws {
        let fixture = try await openCompletions()
        defer { closeCompletions(fixture) }
        let textView = fixture.textView
        let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        fixture.window.contentView?.addSubview(field)
        textView.insertText("o", replacementRange: .notFound)
        let pending = try XCTUnwrap(fixture.coordinator.completionTriggerTask)
        XCTAssertTrue(fixture.window.makeFirstResponder(field))
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(fixture.coordinator.completionRequest)
        XCTAssertFalse(textView.isCompletionActive)
        await pending.value
        XCTAssertFalse(textView.isCompletionActive)
    }

    func testCompletionResigningKeyAndDetachingCancelPendingWork() async throws {
        let fixture = try await openCompletions()
        defer { closeCompletions(fixture) }
        let coordinator = fixture.coordinator
        let textView = fixture.textView
        let window = try XCTUnwrap(fixture.window as? ReplaceDispatchKeyWindow)
        coordinator.requestCompletion(afterApplyingChangeIn: textView)
        let pending = try XCTUnwrap(coordinator.completionTriggerTask)
        window.isDesignatedKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: fixture.window)
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(coordinator.completionRequest)
        await pending.value
        XCTAssertFalse(textView.isCompletionActive)
        let inactive = await coordinator.textView(
            textView, completionItemsAtLocation: textView.textContentManager.documentRange.endLocation
        )
        XCTAssertNil(inactive)
        window.isDesignatedKey = true
        coordinator.requestCompletion(afterApplyingChangeIn: textView)
        let detached = try XCTUnwrap(coordinator.completionTriggerTask)
        fixture.window.contentView = nil
        XCTAssertNil(textView.window)
        XCTAssertTrue(detached.isCancelled)
        XCTAssertNil(coordinator.completionRequest)
    }

    func testCompletionRejectedSecondRangeCannotArmUnrelatedEdit() throws {
        let source = EditorDocumentSourceSnapshot(source: "ab", revision: 1)
        let binding = EditorDocumentBindingID()
        var reject = false
        let contract = EditorDocumentSourceContract(
            bindingID: binding, snapshot: { source }, lifecycle: { _ in },
            writer: { event in
                switch event {
                case .activate:
                    if reject { return .rejected(source) }
                    return .activated(source)
                case .release: return .released
                }
            },
            pendingSource: { _ in }, publish: { _ in .rejected(source) }
        )
        let view = MarkdownTextView(
            text: .constant(source.source), styledText: nil, selection: .constant(nil), showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "a"), documentBindingID: binding,
            onDocumentBindingLifecycle: { _ in }, documentSourceContract: contract
        )
        let fixture = try makeFixture(representable: view, source: source.source)
        defer { closeCompletions(fixture) }
        let textView = fixture.textView
        let document = textView.textContentManager.documentRange
        let first = try XCTUnwrap(NSTextRange(location: document.location, end: document.location))
        let last = try XCTUnwrap(NSTextRange(location: document.endLocation, end: document.endLocation))
        XCTAssertTrue(textView.shouldChangeText(in: first, replacementString: "#"))
        XCTAssertTrue(fixture.coordinator.proposedCompletion?.range === first)
        XCTAssertNil(fixture.coordinator.completionAfterEdit)
        reject = true
        XCTAssertFalse(textView.shouldChangeText(in: last, replacementString: "#"))
        XCTAssertNil(fixture.coordinator.proposedCompletion)
        XCTAssertNil(fixture.coordinator.completionAfterEdit)
        reject = false
        XCTAssertTrue(textView.shouldChangeText(in: first, replacementString: " "))
        XCTAssertNil(fixture.coordinator.completionAfterEdit)
        XCTAssertNil(fixture.coordinator.completionTriggerTask)
    }

    func testCompletionClosingDelimitersReleaseReturnImmediately() async throws {
        for (prefix, delimiter) in [("[link](p", ")"), ("<Card", ">")] {
            let fixture = try await openCompletions(source: prefix)
            defer { closeCompletions(fixture) }
            let textView = fixture.textView
            textView.insertText(delimiter, replacementRange: .notFound)
            XCTAssertEqual(Self.text(in: textView), prefix + delimiter)
            XCTAssertFalse(textView.isCompletionActive)
            XCTAssertNil(fixture.coordinator.completionRequest)
            XCTAssertNil(fixture.coordinator.completionTriggerTask)
        }
    }

    func testCompletionRepeatedBlockquoteMarkerStillRefreshesSnippets() async throws {
        let fixture = try await openCompletions(source: ">")
        defer { closeCompletions(fixture) }
        let textView = fixture.textView
        textView.insertText(">", replacementRange: .notFound)
        let refresh = try XCTUnwrap(fixture.coordinator.completionTriggerTask)
        await refresh.value
        XCTAssertEqual(Self.text(in: textView), ">>")
        XCTAssertTrue(textView.isCompletionActive)
        let list = try XCTUnwrap(fixture.window.childWindows?
            .compactMap { $0.contentViewController as? STCompletionViewController }.first)
        let item = try XCTUnwrap(list.items.first as? MarkdownCompletionItem)
        XCTAssertEqual(item.completion.kind, .snippet)
        XCTAssertEqual(item.completion.replacementRange, NSRange(location: 0, length: 2))
    }

    func testCompletionBackspaceRefreshesTheShorterPrefix() async throws {
        let fixture = try await openCompletions(source: "[link](po")
        defer { closeCompletions(fixture) }
        let textView = fixture.textView
        let list = try XCTUnwrap(fixture.window.childWindows?
            .compactMap { $0.contentViewController as? STCompletionViewController }.first)
        let previous = try XCTUnwrap(list.items.first)
        XCTAssertEqual(list.items.count, 1)
        textView.deleteBackward(nil)
        XCTAssertTrue(textView.isCompletionActive)
        fixture.coordinator.textView(textView, insertCompletionItem: previous)
        XCTAssertEqual(Self.text(in: textView), "[link](p")
        let refresh = try XCTUnwrap(fixture.coordinator.completionTriggerTask)
        await refresh.value
        try await waitForCompletion { list.items.count == 2 }
        let item = try XCTUnwrap(list.items.first as? MarkdownCompletionItem)
        XCTAssertEqual(item.completion.replacementRange, NSRange(location: 7, length: 1))
        fixture.coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "[link](" + item.completion.insertText)
    }

    func testCompletionYieldsToZhuyinCompositionImmediately() async throws {
        let fixture = try await openCompletions()
        defer { closeCompletions(fixture) }
        let textView = fixture.textView
        textView.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        XCTAssertFalse(textView.isCompletionActive)
        XCTAssertNil(fixture.coordinator.completionRequest)
        XCTAssertTrue(textView.hasMarkedText())
        textView.insertText("中", replacementRange: .notFound)
        XCTAssertEqual(Self.text(in: textView), "[link](p中")
        XCTAssertFalse(textView.hasMarkedText())
    }

    private func openCompletions(source: String = "[link](p") async throws -> Fixture {
        let model = Model()
        model.sourceA = source
        let view = representable(
            text: Binding(get: { model.sourceA }, set: { model.sourceA = $0 }),
            identity: EditorDocumentIdentity(rawValue: "page.mdx"), bindingID: EditorDocumentBindingID(), model: model
        )
        let fixture = try makeFixture(representable: view, source: source, window: makeCompletionTestWindow())
        fixture.coordinator.updateCompletionWorkspace(CompletionWorkspace(
            currentFilePath: "page.mdx", markdownFilePaths: ["post.md", "page.md"], componentNames: ["Card"]
        ))
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: source.utf16.count, length: 0)
        fixture.scrollView.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
        fixture.coordinator.requestCompletion(afterApplyingChangeIn: fixture.textView)
        let trigger = try XCTUnwrap(fixture.coordinator.completionTriggerTask)
        await trigger.value
        XCTAssertTrue(fixture.textView.isCompletionActive)
        return fixture
    }

    private func closeCompletions(_ fixture: Fixture) {
        MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
        fixture.window.orderOut(nil)
    }
}

@MainActor
private final class DroppingCompletionTextView: STTextView {
    var attempts = 0

    override func complete(_: Any?) {
        attempts += 1
    }
}
