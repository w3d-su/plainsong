import AppKit
@testable import EditorKit
import MarkdownCore
import SwiftUI
import XCTest

/// An App update that arrives during a composition or an image import waits until that input ends.
/// Writing the text again when the view already shows it erases every attribute and moves the page.
@MainActor
final class EditorDeferredTransitionRetryTests: XCTestCase {
    private typealias Support = EditorReplaceBatchSpikeSupport

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testAnUpdateDuringACompositionKeepsStylesScrollAndCaretAfterTheCommit() async throws {
        try await assertRetryKeepsThePage { fixture, deliverUpdate in
            Self.compose("ㄊ", in: fixture.textView)
            deliverUpdate()
            fixture.textView.insertText("台", replacementRange: .notFound)
        }
    }

    /// The key can arrive before the cancelled composition is settled.
    func testAnUpdateDuringACompositionKeepsStylesScrollAndCaretAfterEscapeAndAKey() async throws {
        try await assertRetryKeepsThePage { fixture, deliverUpdate in
            Self.compose("ㄊ", in: fixture.textView)
            deliverUpdate()
            fixture.textView.unmarkText()
            fixture.textView.insertText("a", replacementRange: .notFound)
        }
    }

    func testAnUpdateDuringAnImageImportKeepsStylesScrollAndCaret() async throws {
        try await assertRetryKeepsThePage { fixture, deliverUpdate in
            XCTAssertTrue(fixture.coordinator.beginAsynchronousTextMutationLease(in: fixture.textView))
            deliverUpdate()
            fixture.coordinator.endAsynchronousTextMutationLease()
        }
    }

    /// An Inspector edit during an image import that then fails: the view still shows the old text, and
    /// the next key would publish it over the newer one. Undo would edit the newer text at the old offsets.
    func testASourceThatChangedDuringAFailedImageImportIsInstalled() async throws {
        let fixture = try Support.makeFixture(source: "old text", selectionBinding: .constant(nil))
        let history = try XCTUnwrap(fixture.textView.undoManager)
        fixture.textView.textSelection = NSRange(location: 3, length: 0)
        fixture.textView.insertText(" typed", replacementRange: .notFound)
        XCTAssertEqual(fixture.model.source, "old typed text")
        XCTAssertTrue(history.canUndo)

        XCTAssertTrue(fixture.coordinator.beginAsynchronousTextMutationLease(in: fixture.textView))
        fixture.model.source = "a much newer text"
        fixture.model.revision += 1
        fixture.representable.updateRepresentedTextView(fixture.scrollView, coordinator: fixture.coordinator)
        XCTAssertEqual(Support.viewText(in: fixture.textView), "old typed text")

        fixture.coordinator.endAsynchronousTextMutationLease()
        await runRetry()

        XCTAssertEqual(Support.viewText(in: fixture.textView), "a much newer text")
        XCTAssertFalse(history.canUndo, "Undo still holds edits of the replaced text")
        history.undo()
        XCTAssertEqual(Support.viewText(in: fixture.textView), "a much newer text")
        XCTAssertEqual(fixture.model.source, "a much newer text")
        fixture.textView.textSelection = NSRange(location: 17, length: 0)
        fixture.textView.insertText("!", replacementRange: .notFound)
        XCTAssertEqual(fixture.model.source, "a much newer text!")
    }

    /// The word count of one phrase arrives while the next one is composed, through SwiftUI as in App.
    func testTheWordCountDuringTheNextPhraseDoesNotReplaceTheDocument() async throws {
        let text = String(repeating: "some **bold** words\n", count: 200)
        let session = DocumentSession(text: text, isDirty: true)
        let model = Support.Model(source: text)
        model.onAcceptedPublication = { session.replaceText($0.source, refreshStatistics: false) }
        let hostingView = NSHostingView(rootView: Host(session: session, model: model))
        hostingView.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        let window = EditorFindControllerTestSupport.registerWindowForTeardown(NSWindow(
            contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false
        ))
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        let textView = try XCTUnwrap(Self.editor(in: hostingView))
        let coordinator = try XCTUnwrap(textView.textDelegate as? MarkdownTextViewCoordinator)
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        try await EditorFindControllerTestSupport.waitUntil(timeout: 5) {
            coordinator.lastAppliedHighlightFoldPlan != nil
        }
        var wholeDocumentEdits = 0
        let countEdit: @MainActor () -> Void = {
            guard storage.editedMask.contains(.editedCharacters) else { return }
            if storage.editedRange.length == storage.length { wholeDocumentEdits += 1 }
        }
        let observer = NotificationToken(NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { _ in
            MainActor.assumeIsolated { countEdit() }
        })
        defer { withExtendedLifetime(observer) {} }

        textView.textSelection = NSRange(location: 0, length: 0)
        textView.insertText("台", replacementRange: .notFound)
        for word in ["灣", "注", "音"] {
            Self.compose("ㄊ", in: textView)
            let prepared = coordinator.preparedDocumentTransitionGeneration
            session.refreshStatistics()
            try await EditorFindControllerTestSupport.waitUntil(timeout: 5) {
                coordinator.preparedDocumentTransitionGeneration != prepared
            }
            textView.insertText(word, replacementRange: .notFound)
            await runRetry()
        }

        XCTAssertEqual(wholeDocumentEdits, 0)
        XCTAssertNotNil(coordinator.lastAppliedHighlightFoldPlan)
        XCTAssertEqual(session.text, "台灣注音" + text)
        XCTAssertEqual(storage.string, session.text)
    }

    private func assertRetryKeepsThePage(
        file: StaticString = #filePath, line: UInt = #line,
        after input: (Support.Fixture, _ deliverUpdate: () -> Void) -> Void
    ) async throws {
        let source = String(repeating: "# Heading\n\nsome **bold** words\n\n", count: 100)
        let middle = (source as NSString).range(
            of: "words", range: NSRange(location: source.utf16.count / 2, length: 100)
        ).location
        let fixture = try Support.makeFixture(
            source: source, selection: NSRange(location: middle, length: 0),
            enableWYSIWYG: true, selectionBinding: .constant(nil)
        )
        let driver = EditorReconciledPresentationTestDriver(fixture: fixture)
        defer { driver.stop() }
        driver.installInitialPresentation()
        fixture.textView.scrollRangeToVisible(fixture.textView.selectedRange())
        fixture.window.contentView?.layoutSubtreeIfNeeded()

        input(fixture) {
            fixture.representable.updateRepresentedTextView(fixture.scrollView, coordinator: fixture.coordinator)
        }
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: fixture.textView), file: file, line: line)
        let styledText = NSAttributedString(attributedString: storage)
        let origin = fixture.scrollView.contentView.bounds.origin
        let caret = Self.lineRect(atCaretOf: fixture.textView)
        XCTAssertNotNil(fixture.coordinator.deferredCandidate, "no retry is waiting", file: file, line: line)
        XCTAssertGreaterThan(origin.y, 0, file: file, line: line)
        XCTAssertGreaterThan(caret.height, 0, file: file, line: line)

        await runRetry()
        fixture.window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertTrue(fixture.coordinator.isPreparedDocumentInstalled, file: file, line: line)
        XCTAssertTrue(storage.isEqual(to: styledText), "the retry rewrote the text", file: file, line: line)
        XCTAssertNotNil(fixture.coordinator.lastAppliedHighlightFoldPlan, file: file, line: line)
        XCTAssertEqual(fixture.scrollView.contentView.bounds.origin, origin, file: file, line: line)
        XCTAssertEqual(Self.lineRect(atCaretOf: fixture.textView), caret, file: file, line: line)
        XCTAssertEqual(fixture.model.source, storage.string, file: file, line: line)
    }

    private func runRetry() async {
        for _ in 0 ..< 16 {
            await Task.yield()
        }
    }

    private static func compose(_ marked: String, in textView: MarkdownSTTextView) {
        textView.setMarkedText(
            marked, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: .notFound
        )
    }

    private static func lineRect(atCaretOf textView: MarkdownSTTextView) -> NSRect {
        let caret = textView.selectedRange().location
        return textView.firstRect(forCharacterRange: NSRange(location: caret, length: 1), actualRange: nil)
    }

    private static func editor(in view: NSView) -> MarkdownSTTextView? {
        if let editor = view as? MarkdownSTTextView { return editor }
        for subview in view.subviews {
            if let editor = editor(in: subview) { return editor }
        }
        return nil
    }

    private struct Host: View {
        @ObservedObject var session: DocumentSession
        let model: Support.Model

        var body: some View {
            MarkdownEditorView(
                text: Binding(get: { model.source }, set: { _ in }),
                fileKind: session.fileKind,
                documentBindingID: model.bindingID,
                documentSourceContract: model.makeContract(),
                _developmentPresentation: .inlineFoldReveal
            )
        }
    }
}
