import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
extension EditorDocumentBindingLifecycleTests {
    func testCompletionReusesOnlyTheCurrentInstalledSnapshot() async throws {
        let prefix = "import Card from 'ui'\n<Ca"
        let paragraph = String(repeating: "長文", count: 85) + "\n\n"
        let source = prefix + "\n" + String(repeating: paragraph, count: 2048)
        var current = EditorDocumentSourceSnapshot(source: source, revision: 1)
        let binding = EditorDocumentBindingID()
        let contract = EditorDocumentSourceContract(
            bindingID: binding, snapshot: { current }, lifecycle: { _ in },
            writer: { _ in .rejected(current) }, pendingSource: { _ in }, publish: { _ in .rejected(current) }
        )
        let view = MarkdownTextView(
            text: .constant(source), styledText: nil, selection: .constant(nil), showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "page.mdx"), documentBindingID: binding,
            onDocumentBindingLifecycle: { _ in }, documentSourceContract: contract
        )
        let fixture = try makeFixture(representable: view, source: source, window: makeCompletionTestWindow())
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
            fixture.window.orderOut(nil)
        }
        let coordinator = fixture.coordinator
        coordinator.updateCompletionWorkspace(CompletionWorkspace(currentFilePath: "page.mdx"))
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: prefix.utf16.count, length: 0)
        XCTAssertTrue(coordinator.canProveCurrentInstalledSource())
        let snapshot = coordinator.completionSource(in: fixture.textView)
        let reused = source.utf8.withContiguousStorageIfAvailable { original in
            snapshot.utf8.withContiguousStorageIfAvailable { $0.baseAddress == original.baseAddress } ?? false
        }
        XCTAssertEqual(reused, true)
        let items = await coordinator.textView(
            fixture.textView, completionItemsAtLocation: CompletionSupportTests.textLocation(in: fixture.textView)
        )
        XCTAssertEqual(items?.compactMap { ($0 as? MarkdownCompletionItem)?.completion.label }, ["Card"])
        coordinator.cancelCompletionRequest()

        let other = STTextView(frame: .zero)
        other.text = "unrelated"
        XCTAssertEqual(coordinator.completionSource(in: other), "unrelated")
        current = EditorDocumentSourceSnapshot(source: "remote", revision: 2)
        coordinator.assignWholeSource("local", to: fixture.textView)
        XCTAssertEqual(coordinator.completionSource(in: fixture.textView), "local")
    }

    private func makeLinkFixture() throws -> (Model, Fixture) {
        let model = Model()
        model.sourceA = "[link]"
        let view = representable(
            text: Binding(get: { model.sourceA }, set: { model.sourceA = $0 }),
            identity: EditorDocumentIdentity(rawValue: "link"), bindingID: EditorDocumentBindingID(), model: model
        )
        let fixture = try makeFixture(representable: view, source: model.sourceA, window: makeCompletionTestWindow())
        fixture.coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["post1.md", "other.md"]))
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        return (model, fixture)
    }

    private func typeLinkOpener(in fixture: Fixture, model: Model) async throws -> NSWindow {
        let textView = fixture.textView
        fixture.scrollView.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
        textView.textSelection = NSRange(location: 6, length: 0)
        textView.insertText("(", replacementRange: textView.selectedRange())
        XCTAssertEqual(model.sourceA, "[link]()")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 7, length: 0))
        let trigger = try XCTUnwrap(fixture.coordinator.completionTriggerTask)
        await trigger.value
        try await waitForCompletion { textView.isCompletionActive }
        return try XCTUnwrap(fixture.window.childWindows?
            .first { $0.contentViewController is STCompletionViewController })
    }

    func testEscapeCancelsQueuedCompletionBeforeThePopupOpens() async throws {
        let (model, fixture) = try makeLinkFixture()
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            fixture.window.orderOut(nil)
        }
        textView.textSelection = NSRange(location: 6, length: 0)
        textView.insertText("(", replacementRange: textView.selectedRange())
        let pending = try XCTUnwrap(coordinator.completionTriggerTask)
        XCTAssertFalse(textView.isCompletionActive)
        textView.cancelOperation(nil)
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(coordinator.completionRequest)
        await pending.value
        XCTAssertFalse(textView.isCompletionActive)
        XCTAssertNil(coordinator.completionTask)
        XCTAssertEqual(model.sourceA, "[link]()")
        textView.cancelOperation(nil)
        try await waitForCompletion { textView.isCompletionActive }
    }

    func testCompletionWindowSurvivesRapidTypingAndClosesOnEmptyResults() async throws {
        let (model, fixture) = try makeLinkFixture()
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            fixture.window.orderOut(nil)
        }
        let popup = try await typeLinkOpener(in: fixture, model: model)
        let list = try XCTUnwrap(popup.contentViewController as? STCompletionViewController)
        let stale = try XCTUnwrap(list.items.first)

        for character in ["p", "o", "1"] {
            textView.insertText(character, replacementRange: textView.selectedRange())
            XCTAssertTrue(popup.isVisible)
        }
        coordinator.textView(textView, insertCompletionItem: stale)
        XCTAssertEqual(model.sourceA, "[link](po1)")
        try await waitForCompletion {
            (list.items.first as? MarkdownCompletionItem)?.completion.replacementRange == NSRange(
                location: 7,
                length: 3
            )
        }
        XCTAssertEqual(list.items.count, 1)
        XCTAssertTrue(popup.isVisible)
        textView.insertText("z", replacementRange: textView.selectedRange())
        try await waitForCompletion { !popup.isVisible }
        XCTAssertNil(coordinator.completionRequest)
    }

    func testCancellingCurrentQueryClosesTheVisiblePopupAndAllowsReopening() async throws {
        let (model, fixture) = try makeLinkFixture()
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            fixture.window.orderOut(nil)
        }
        let popup = try await typeLinkOpener(in: fixture, model: model)
        coordinator.updateCompletionWorkspace(CompletionWorkspace(
            markdownFilePaths: (0 ..< 10000).map { "post-\($0).md" }
        ))
        let cancellation = Task { @MainActor in
            try XCTUnwrap(coordinator.completionTask).cancel()
        }
        let items = await coordinator.textView(
            textView, completionItemsAtLocation: CompletionSupportTests.textLocation(in: textView)
        )
        try await cancellation.value
        XCTAssertNil(items)
        XCTAssertNil(coordinator.completionRequest)
        XCTAssertFalse(popup.isVisible)
        coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["post.md"]))
        textView.complete(nil)
        try await waitForCompletion { textView.isCompletionActive }
        let previous = try XCTUnwrap(coordinator.completionRequest)
        let superseded = Task { @MainActor in [Completion]() }
        coordinator.completionTask = superseded
        textView.complete(nil)
        XCTAssertTrue(superseded.isCancelled)
        XCTAssertTrue(textView.isCompletionActive)
        try await waitForCompletion {
            coordinator.completionRequest != nil && coordinator.completionRequest !== previous
                && coordinator.completionTask == nil
        }
        coordinator.invalidateCompletionItems()
        XCTAssertTrue(textView.isCompletionActive)
        textView.textSelection = NSRange(location: 1, length: 0)
        XCTAssertFalse(textView.isCompletionActive)
        XCTAssertNil(coordinator.completionRequest)
        XCTAssertEqual(model.sourceA, "[link]()")
    }

    func testQueuedCompletionEndsOnDismissalTransitionAndTeardown() throws {
        let model = Model()
        let view = representable(
            text: .constant(model.sourceA), identity: EditorDocumentIdentity(rawValue: "a"),
            bindingID: EditorDocumentBindingID(), model: model
        )
        let fixture = try makeFixture(representable: view, source: model.sourceA)
        defer { fixture.window.orderOut(nil) }
        let coordinator = fixture.coordinator
        func queue() throws -> Task<Void, Never> {
            coordinator.requestCompletion(afterApplyingChangeIn: fixture.textView)
            return try XCTUnwrap(coordinator.completionTriggerTask)
        }
        let dismissed = try queue()
        fixture.textView.cancelComplete(nil)
        XCTAssertTrue(dismissed.isCancelled)
        let switched = try queue()
        let next = representable(
            text: .constant(model.sourceA), identity: EditorDocumentIdentity(rawValue: "b"),
            bindingID: EditorDocumentBindingID(), model: model
        )
        next.updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
        XCTAssertTrue(switched.isCancelled)
        let dismantled = try queue()
        MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
        XCTAssertTrue(dismantled.isCancelled)
        XCTAssertNil(coordinator.completionRequest)
    }

    func waitForCompletion(_ condition: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }
}

@MainActor
func makeCompletionTestWindow() -> ReplaceDispatchKeyWindow {
    let window = ReplaceDispatchKeyWindow(
        contentRect: NSRect(x: 0, y: 0, width: 560, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false
    )
    window.isDesignatedKey = true
    return window
}
