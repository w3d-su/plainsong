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

    func testCompletionWindowSurvivesRapidTypingAndClosesOnEmptyResults() async throws {
        let model = Model()
        model.sourceA = "[link]"
        let view = representable(
            text: Binding(get: { model.sourceA }, set: { model.sourceA = $0 }),
            identity: EditorDocumentIdentity(rawValue: "link"), bindingID: EditorDocumentBindingID(), model: model
        )
        let fixture = try makeFixture(representable: view, source: model.sourceA, window: makeCompletionTestWindow())
        let textView = fixture.textView
        let coordinator = fixture.coordinator
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: coordinator)
            fixture.window.orderOut(nil)
        }
        coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["post1.md", "other.md"]))
        XCTAssertTrue(fixture.window.makeFirstResponder(textView))
        textView.textSelection = NSRange(location: 6, length: 0)
        textView.insertText("(", replacementRange: textView.selectedRange())
        XCTAssertEqual(model.sourceA, "[link]()")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 7, length: 0))
        try await waitForCompletion { textView.isCompletionActive }
        let popup = try XCTUnwrap(fixture.window.childWindows?
            .first { $0.contentViewController is STCompletionViewController })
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
