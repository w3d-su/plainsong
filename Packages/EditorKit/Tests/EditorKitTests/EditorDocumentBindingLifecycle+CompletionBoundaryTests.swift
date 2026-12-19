import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
extension EditorDocumentBindingLifecycleTests {
    func testCompletionOnSelectedTextDoesNotArmAnOrdinaryOverwrite() throws {
        for useEscape in [false, true] {
            let (model, fixture) = try makeLinkFixture(source: "[link](old)")
            defer { closeCompletionFixture(fixture) }
            let view = fixture.textView
            view.textSelection = NSRange(location: 7, length: 3)
            if useEscape {
                view.cancelOperation(nil)
            } else {
                XCTAssertTrue(try view.performKeyEquivalent(with: completionEvent(" ", 49, .control, in: fixture)))
            }
            assertCompletionEnded(in: fixture)
            view.insertText("p", replacementRange: .notFound)
            XCTAssertEqual(model.sourceA, "[link](p)")
            assertCompletionEnded(in: fixture)
        }
    }

    func testCompletionSilentTextKitRefusalReleasesTheOldAndNewRequests() async throws {
        let fixture = try await openCompletionFixture("[link](po")
        defer { closeCompletionFixture(fixture) }
        let view = fixture.textView
        let selection = try XCTUnwrap(view.textLayoutManager.textSelections.first)
        let old = try XCTUnwrap(visibleCompletionList(in: fixture).items.first)
        // A logical selection may be empty but is not a TextKit insertion point.
        selection.isLogical = true
        XCTAssertEqual(view.selectedRange(), NSRange(location: 9, length: 0))
        view.complete(nil)
        await fixture.coordinator.completionTriggerTask?.value
        assertCompletionEnded(in: fixture)
        selection.isLogical = false
        fixture.coordinator.textView(view, insertCompletionItem: old)
        XCTAssertEqual(Self.text(in: view), "[link](po")
        view.complete(nil)
        try await waitForCompletion { view.isCompletionActive }
    }

    func testCompletionEscapeDismissesTheQueueBeforeLookup() async throws {
        let (_, fixture) = try makeLinkFixture(source: "[link](p")
        defer { closeCompletionFixture(fixture) }
        let view = fixture.textView
        view.textSelection = NSRange(location: 8, length: 0)
        view.complete(nil)
        let task = try XCTUnwrap(fixture.coordinator.completionTriggerTask)
        view.cancelOperation(nil)
        XCTAssertTrue(task.isCancelled)
        await task.value
        assertCompletionEnded(in: fixture)
    }

    func testCompletionCannotStartDuringComposition() throws {
        let (_, fixture) = try makeLinkFixture(source: "[link](p")
        defer { closeCompletionFixture(fixture) }
        let view = fixture.textView
        view.textSelection = NSRange(location: 8, length: 0)
        view.setMarkedText("ㄅ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        view.complete(nil)
        assertCompletionEnded(in: fixture)
        XCTAssertTrue(view.hasMarkedText())
        view.unmarkText()
    }

    func testCompletionLosingFocusReleasesReturnAndTabAndRejectsRetainedItems() async throws {
        for (characters, key) in [("\r", UInt16(36)), ("\t", UInt16(48))] {
            let fixture = try await openCompletionFixture("[link](po")
            defer { closeCompletionFixture(fixture) }
            let item = try XCTUnwrap(visibleCompletionList(in: fixture).items.first)
            let search = NSSearchField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
            fixture.window.contentView?.addSubview(search)
            XCTAssertTrue(fixture.window.makeFirstResponder(search))
            XCTAssertFalse(fixture.window.firstResponder === fixture.textView)
            assertCompletionEnded(in: fixture)
            try NSApp.sendEvent(completionEvent(characters, key, in: fixture))
            XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
            fixture.coordinator.textView(fixture.textView, insertCompletionItem: item)
            XCTAssertEqual(Self.text(in: fixture.textView), "[link](po")
            XCTAssertTrue(fixture.coordinator.recentCompletionIDs.isEmpty)
        }
    }

    func testCompletionDisabledEditorRejectsAnAlreadyVisibleItem() async throws {
        let fixture = try await openCompletionFixture("[link](po")
        defer { closeCompletionFixture(fixture) }
        let item = try XCTUnwrap(visibleCompletionList(in: fixture).items.first)
        fixture.textView.isEditable = false
        assertCompletionEnded(in: fixture)
        fixture.coordinator.textView(fixture.textView, insertCompletionItem: item)
        fixture.textView.complete(nil)
        assertCompletionEnded(in: fixture)
        XCTAssertEqual(Self.text(in: fixture.textView), "[link](po")
        XCTAssertTrue(fixture.coordinator.recentCompletionIDs.isEmpty)
    }

    func testCompletionWindowResignationAndDetachmentEndPendingWork() async throws {
        let fixture = try await openCompletionFixture("[link](po")
        defer { closeCompletionFixture(fixture) }
        let window = try XCTUnwrap(fixture.window as? ReplaceDispatchKeyWindow)
        let coordinator = fixture.coordinator
        let view = fixture.textView
        func resign() {
            window.isDesignatedKey = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            assertCompletionEnded(in: fixture)
        }
        resign()
        view.complete(nil)
        assertCompletionEnded(in: fixture)
        coordinator.requestCompletion(in: view)
        assertCompletionEnded(in: fixture)
        window.isDesignatedKey = true
        view.complete(nil)
        XCTAssertNotNil(view.queuedCompletion)
        resign()
        window.isDesignatedKey = true
        coordinator.requestCompletion(in: view)
        let pending = try XCTUnwrap(coordinator.completionTriggerTask)
        resign()
        XCTAssertTrue(pending.isCancelled)
        await pending.value
        window.isDesignatedKey = true
        view.complete(nil)
        XCTAssertNotNil(view.queuedCompletion)
        window.contentView = nil
        XCTAssertNil(view.window)
        assertCompletionEnded(in: fixture)
    }

    func testCompletionFocusLossDuringLookupDiscardsEvenNoncooperatingResults() async throws {
        let fixture = try await openCompletionFixture("[link](po")
        defer { closeCompletionFixture(fixture) }
        let item = try XCTUnwrap(visibleCompletionList(in: fixture).items.first as? MarkdownCompletionItem)
        let coordinator = fixture.coordinator
        let request = coordinator.beginCompletionRequest(in: fixture.textView)
        let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        fixture.window.contentView?.addSubview(field)
        let query = Task { @MainActor in
            XCTAssertTrue(fixture.window.makeFirstResponder(field))
            return [item.completion]
        }
        let rows = await coordinator.resolveCompletionItems(query, for: request)
        XCTAssertTrue(query.isCancelled)
        XCTAssertNil(rows)
        assertCompletionEnded(in: fixture)
    }

    func testCompletionRejectedWriterClosesQueuedAndVisibleListsEvenForEqualSource() async throws {
        for visible in [true, false] {
            let source = EditorDocumentSourceSnapshot(source: "[link](po", revision: 1)
            let binding = EditorDocumentBindingID()
            var rejections = 0
            let contract = EditorDocumentSourceContract(
                bindingID: binding, snapshot: { source }, lifecycle: { _ in },
                writer: {
                    switch $0 {
                    case .activate:
                        rejections += 1
                        return .rejected(source)
                    case .release: return .released
                    }
                }, pendingSource: { _ in }, publish: { _ in
                    XCTFail("A rejected writer cannot publish")
                    return .rejected(source)
                }
            )
            let view = MarkdownTextView(
                text: .constant(source.source), styledText: nil, selection: .constant(nil), showsLineNumbers: false,
                documentIdentity: EditorDocumentIdentity(rawValue: "shared"), documentBindingID: binding,
                onDocumentBindingLifecycle: { _ in }, documentSourceContract: contract
            )
            let fixture = try makeFixture(
                representable: view, source: source.source, window: makeCompletionTestWindow()
            )
            defer { closeCompletionFixture(fixture) }
            fixture.coordinator.updateCompletionWorkspace(CompletionWorkspace(markdownFilePaths: ["post.md"]))
            XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
            fixture.textView.textSelection = NSRange(location: source.source.utf16.count, length: 0)
            fixture.textView.complete(nil)
            if visible {
                try await waitForCompletion { fixture.textView.isCompletionActive }
            } else {
                XCTAssertNotNil(fixture.textView.queuedCompletion)
            }
            let before = rejections
            fixture.textView.insertText("s", replacementRange: .notFound)
            XCTAssertEqual(rejections, before + 1)
            XCTAssertEqual(Self.text(in: fixture.textView), source.source)
            assertCompletionEnded(in: fixture)
        }
    }

    func testCompletionClosingLinkAndComponentGiveImmediateReturnToTheEditor() async throws {
        for (prefix, typed) in [("[link](post1.md", ")"), ("<Card", ">")] {
            let fixture = try await openCompletionFixture(prefix)
            defer { closeCompletionFixture(fixture) }
            fixture.textView.insertText(typed, replacementRange: .notFound)
            assertCompletionEnded(in: fixture)
            try NSApp.sendEvent(completionEvent("\r", 36, in: fixture))
            XCTAssertEqual(Self.text(in: fixture.textView), prefix + typed + "\n")
            XCTAssertTrue(fixture.coordinator.recentCompletionIDs.isEmpty)
        }
    }

    func testCompletionStillFiltersAngleBracketsInSnippetsAndPaths() async throws {
        for (prefix, kind) in [(">", Completion.Kind.snippet), ("[link](p", .filePath)] {
            let fixture = try await openCompletionFixture(prefix)
            defer { closeCompletionFixture(fixture) }
            let list = try visibleCompletionList(in: fixture)
            fixture.textView.insertText(">", replacementRange: .notFound)
            XCTAssertTrue(fixture.textView.isCompletionActive)
            try await waitForCompletion {
                guard let item = list.items.first as? MarkdownCompletionItem else { return false }
                return item.request === fixture.coordinator.completionRequest &&
                    item.completion.kind == kind && item.completion.replacementRange.length == 2
            }
            if kind == .filePath {
                XCTAssertEqual((list.items.first as? MarkdownCompletionItem)?.completion.label, "p>age.md")
            }
        }
    }

    func testCompletionLastLanguageCharacterDoesNotEatImmediateReturn() async throws {
        let (model, fixture) = try makeLinkFixture(source: "")
        defer { closeCompletionFixture(fixture) }
        let marker = String(repeating: "\u{60}", count: 3)
        let view = fixture.textView
        view.textSelection = NSRange(location: 0, length: 0)
        for key in marker + "swif" {
            view.insertText(String(key), replacementRange: .notFound)
        }
        try await waitForCompletion { view.isCompletionActive }
        view.insertText("t", replacementRange: .notFound)
        try NSApp.sendEvent(completionEvent("\r", 36, in: fixture))
        XCTAssertEqual(model.sourceA, marker + "swift\n\n" + marker)
        XCTAssertTrue(fixture.coordinator.recentCompletionIDs.isEmpty)
        assertCompletionEnded(in: fixture)
    }

    func testCompletionRefreshingPathDoesNotEatImmediateTabOrReturn() async throws {
        for (key, code) in [("\t", UInt16(48)), ("\r", UInt16(36))] {
            let fixture = try await openCompletionFixture("[link](po")
            defer { closeCompletionFixture(fixture) }
            fixture.textView.insertText("s", replacementRange: .notFound)
            XCTAssertTrue(fixture.textView.isCompletionActive)
            try NSApp.sendEvent(completionEvent(key, code, in: fixture))
            XCTAssertEqual(Self.text(in: fixture.textView), "[link](pos" + (code == 36 ? "\n" : "\t"))
            XCTAssertTrue(fixture.coordinator.recentCompletionIDs.isEmpty)
            assertCompletionEnded(in: fixture)
        }
    }

    func testCompletionFocusedListStillAcceptsReturn() async throws {
        let fixture = try await openCompletionFixture("[link](po")
        defer { closeCompletionFixture(fixture) }
        try NSApp.sendEvent(completionEvent("\r", 36, in: fixture))
        XCTAssertEqual(Self.text(in: fixture.textView), "[link](post1.md")
        XCTAssertEqual(fixture.coordinator.recentCompletionIDs, ["filePath:post1.md"])
    }

    private func openCompletionFixture(_ source: String) async throws -> Fixture {
        let (_, fixture) = try makeLinkFixture(source: source)
        fixture.coordinator.updateCompletionWorkspace(CompletionWorkspace(
            currentFilePath: "page.mdx", markdownFilePaths: ["post1.md", "p>age.md"], componentNames: ["Card"]
        ))
        fixture.textView.textSelection = NSRange(location: source.utf16.count, length: 0)
        fixture.scrollView.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
        fixture.textView.complete(nil)
        try await waitForCompletion { fixture.textView.isCompletionActive }
        return fixture
    }

    private func closeCompletionFixture(_ fixture: Fixture) {
        MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
        fixture.window.orderOut(nil)
    }

    private func assertCompletionEnded(in fixture: Fixture, line: UInt = #line) {
        XCTAssertFalse(fixture.textView.isCompletionActive, line: line)
        XCTAssertFalse(fixture.textView.hasRequestedCompletion, line: line)
        XCTAssertNil(fixture.textView.queuedCompletion, line: line)
        XCTAssertNil(fixture.coordinator.completionRequest, line: line)
        XCTAssertNil(fixture.coordinator.completionTriggerTask, line: line)
        XCTAssertNil(fixture.coordinator.completionTask, line: line)
    }

    private func completionEvent(
        _ characters: String, _ key: UInt16, _ flags: NSEvent.ModifierFlags = [], in fixture: Fixture
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key
        ))
    }
}
