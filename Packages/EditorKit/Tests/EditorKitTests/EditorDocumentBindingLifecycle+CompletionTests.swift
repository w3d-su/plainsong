import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
extension EditorDocumentBindingLifecycleTests {
    func testCompletionReusesOnlyTheCurrentInstalledSnapshot() throws {
        let source = "import Card from 'ui'\n<Ca\n" + String(repeating: "長文\n", count: 4096)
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
        let fixture = try makeFixture(representable: view, source: source)
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
            fixture.window.orderOut(nil)
        }
        let coordinator = fixture.coordinator
        XCTAssertTrue(coordinator.canProveCurrentInstalledSource())
        let snapshot = coordinator.completionSource(in: fixture.textView)
        let reused = source.utf8.withContiguousStorageIfAvailable { original in
            snapshot.utf8.withContiguousStorageIfAvailable { $0.baseAddress == original.baseAddress } ?? false
        }
        XCTAssertEqual(reused, true)

        let other = STTextView(frame: .zero)
        other.text = "unrelated"
        XCTAssertEqual(coordinator.completionSource(in: other), "unrelated")
        current = EditorDocumentSourceSnapshot(source: "remote", revision: 2)
        coordinator.assignWholeSource("local", to: fixture.textView)
        XCTAssertEqual(coordinator.completionSource(in: fixture.textView), "local")
    }

    func makeLinkFixture(source: String = "[link]") throws -> (Model, Fixture) {
        let model = Model()
        model.sourceA = source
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

    func testManualCompletionEndsBeforeLookupOnCaretMovementEditsAndComposition() throws {
        let (_, fixture) = try makeLinkFixture(source: "[link](p)")
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            fixture.window.orderOut(nil)
        }
        textView.textSelection = NSRange(location: 8, length: 0)
        func checkCancellation(_ change: () -> Void, line: UInt = #line) throws {
            textView.complete(nil)
            let queued = try XCTUnwrap(textView.queuedCompletion, line: line)
            XCTAssertTrue(queued === coordinator.completionRequest, line: line)
            XCTAssertFalse(textView.isCompletionActive, line: line)
            change()
            XCTAssertFalse(textView.hasRequestedCompletion, line: line)
            XCTAssertNil(textView.queuedCompletion, line: line)
            XCTAssertNil(coordinator.completionRequest, line: line)
            XCTAssertNil(coordinator.completionTriggerTask, line: line)
        }
        try checkCancellation {
            textView.textSelection = NSRange(location: 1, length: 0)
            textView.textSelection = NSRange(location: 8, length: 0)
        }
        try checkCancellation { textView.deleteBackward(nil) }
        XCTAssertEqual(textView.text, "[link]()")
        try checkCancellation { textView.insertText(" ", replacementRange: .notFound) }
        try checkCancellation {
            coordinator.invalidateCompletionItems()
            coordinator.assignWholeSource("[link](p)", to: textView)
        }
        try checkCancellation {
            textView.setMarkedText("ㄅ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        }
        XCTAssertTrue(textView.hasMarkedText())
        textView.unmarkText()
    }

    func testManualCompletionRefreshesBeforeTheDelegateRuns() async throws {
        let (model, fixture) = try makeLinkFixture(source: "[link]()")
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            fixture.window.orderOut(nil)
        }
        fixture.scrollView.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
        textView.textSelection = NSRange(location: 7, length: 0)
        textView.complete(nil)
        XCTAssertFalse(textView.isCompletionActive)
        textView.insertText("p", replacementRange: .notFound)
        let trigger = try XCTUnwrap(coordinator.completionTriggerTask)
        XCTAssertEqual(model.sourceA, "[link](p)")
        await trigger.value
        XCTAssertFalse(trigger.isCancelled)
        try await waitForCompletion { textView.isCompletionActive }
        let list = try visibleCompletionList(in: fixture)
        let item = try XCTUnwrap(list.items.first as? MarkdownCompletionItem)
        XCTAssertEqual(item.completion.replacementRange, NSRange(location: 7, length: 1))
        XCTAssertTrue(item.request === coordinator.completionRequest)
    }

    func testTypingDuringManualSupersessionRefreshesTheVisibleList() async throws {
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
        let running = Task { @MainActor in [Completion]() }
        coordinator.completionTask = running
        textView.complete(nil)
        XCTAssertTrue(running.isCancelled)
        textView.insertText("p", replacementRange: .notFound)
        XCTAssertTrue(popup.isVisible)
        coordinator.textView(textView, insertCompletionItem: stale)
        XCTAssertEqual(model.sourceA, "[link](p)")
        let trigger = try XCTUnwrap(coordinator.completionTriggerTask)
        await trigger.value
        XCTAssertFalse(trigger.isCancelled)
        try await waitForCompletion {
            (list.items.first as? MarkdownCompletionItem)?.completion.replacementRange == NSRange(
                location: 7,
                length: 1
            )
        }
        XCTAssertTrue(popup.isVisible)
    }

    func testDismantlingAnInstalledBindingForgetsTheTypedFence() throws {
        let (_, fixture) = try makeLinkFixture(source: "")
        defer { fixture.window.orderOut(nil) }
        let editor = fixture.textView
        editor.textSelection = NSRange(location: 0, length: 0)
        for key in "```js" {
            editor.insertText(String(key), replacementRange: .notFound)
        }
        let caret = editor.selectedRange()
        XCTAssertTrue(editor.typedFenceOpener.ends(at: caret))
        MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
        XCTAssertFalse(editor.typedFenceOpener.ends(at: caret))
        assertCompletionEnded(in: fixture)
    }

    func testTypedFenceBelongsToTheInstalledDocumentAndBindingEvenWithIdenticalText() throws {
        let block = "\n```\ncode\n```"
        for changeIdentity in [true, false] {
            let (model, fixture) = try makeLinkFixture(source: block)
            let editor = fixture.textView
            let coordinator = fixture.coordinator
            defer {
                MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
                fixture.window.orderOut(nil)
            }
            let identity = try XCTUnwrap(coordinator.currentDocumentIdentity)
            let binding = try XCTUnwrap(coordinator.installedDocument.installedBindingID)
            editor.textSelection = NSRange(location: 0, length: 0)
            for key in "```js" {
                editor.insertText(String(key), replacementRange: .notFound)
            }
            let caret = editor.selectedRange()
            XCTAssertEqual(model.sourceA, "```js" + block)
            let current = representable(
                text: .constant(model.sourceA), identity: identity, bindingID: binding, model: model
            )
            current.updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
            XCTAssertTrue(editor.typedFenceOpener.ends(at: caret))

            model.sourceB = model.sourceA
            let next = representable(
                text: Binding(get: { model.sourceB }, set: { model.sourceB = $0 }),
                identity: changeIdentity ? EditorDocumentIdentity(rawValue: "next") : identity,
                bindingID: changeIdentity ? binding : EditorDocumentBindingID(), model: model
            )
            next.updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
            XCTAssertEqual(editor.selectedRange(), caret)
            assertCompletionEnded(in: fixture)
            XCTAssertFalse(editor.typedFenceOpener.ends(at: caret))
            editor.insertText("\n", replacementRange: .notFound)
            XCTAssertEqual(model.sourceB, "```js\n" + block)
            XCTAssertEqual(model.sourceA, "```js" + block)
        }
    }

    func testUnownedPopupClosesOnEqualSourceRebindingAndDismantle() async throws {
        for rebind in [true, false] {
            let (model, fixture) = try makeLinkFixture()
            let coordinator = fixture.coordinator
            defer {
                if fixture.textView.textDelegate != nil {
                    MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
                }
                fixture.window.orderOut(nil)
            }
            let popup = try await typeLinkOpener(in: fixture, model: model)
            coordinator.invalidateCompletionItems()
            XCTAssertTrue(popup.isVisible)
            if rebind {
                let next = representable(
                    text: .constant(model.sourceA), identity: EditorDocumentIdentity(rawValue: "next"),
                    bindingID: EditorDocumentBindingID(), model: model
                )
                next.updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
                XCTAssertEqual(coordinator.currentDocumentIdentity, EditorDocumentIdentity(rawValue: "next"))
            } else {
                MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            }
            XCTAssertFalse(popup.isVisible, "rebind = \(rebind)")
            XCTAssertNil(popup.parent)
        }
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
        let list = try XCTUnwrap(popup.contentViewController as? STCompletionViewController)
        let row = try XCTUnwrap(list.items.first as? MarkdownCompletionItem)
        let request = coordinator.beginCompletionRequest(in: textView)
        let query = Task { @MainActor in [row.completion] }
        query.cancel()
        let items = await coordinator.resolveCompletionItems(query, for: request)
        XCTAssertNil(items)
        XCTAssertNil(coordinator.completionTask)
        XCTAssertNil(coordinator.completionRequest)
        XCTAssertFalse(popup.isVisible)
        coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["post.md"]))
        textView.complete(nil)
        try await waitForCompletion { textView.isCompletionActive }
        let reopened = try visibleCompletionList(in: fixture)
        let previous = try XCTUnwrap(coordinator.completionRequest)
        let superseded = Task { @MainActor in [Completion]() }
        coordinator.completionTask = superseded
        textView.complete(nil)
        XCTAssertTrue(superseded.isCancelled)
        XCTAssertTrue(textView.isCompletionActive)
        let replacement = try XCTUnwrap(coordinator.completionRequest)
        XCTAssertFalse(replacement === previous)
        try await waitForCompletion {
            (reopened.items.first as? MarkdownCompletionItem)?.request === replacement
        }
        XCTAssertNil(coordinator.completionTask)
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
        let fixture = try makeFixture(representable: view, source: model.sourceA, window: makeCompletionTestWindow())
        defer { fixture.window.orderOut(nil) }
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        let coordinator = fixture.coordinator
        func queue() throws -> Task<Void, Never> {
            coordinator.requestCompletion(in: fixture.textView)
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

    func assertCompletionEnded(in fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(fixture.textView.isCompletionActive, file: file, line: line)
        XCTAssertFalse(fixture.textView.hasRequestedCompletion, file: file, line: line)
        XCTAssertNil(fixture.textView.queuedCompletion, file: file, line: line)
        XCTAssertNil(fixture.coordinator.completionAfterEdit, file: file, line: line)
        XCTAssertNil(fixture.coordinator.completionRequest, file: file, line: line)
        XCTAssertNil(fixture.coordinator.completionTriggerTask, file: file, line: line)
        XCTAssertNil(fixture.coordinator.completionTask, file: file, line: line)
    }

    func visibleCompletionList(in fixture: Fixture) throws -> STCompletionViewController {
        try XCTUnwrap(fixture.window.childWindows?.compactMap {
            $0.isVisible ? $0.contentViewController as? STCompletionViewController : nil
        }.first)
    }

    func waitForCompletion(_ condition: @escaping @MainActor () -> Bool) async throws {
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
