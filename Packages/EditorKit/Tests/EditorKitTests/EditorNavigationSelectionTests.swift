import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

/// One change in the app can update the window several times: SwiftUI updates the window's content, and the
/// App scene then sets the same root view again. The first update applies an editor jump. The selection binding
/// follows on the next main turn, and an update can still be given the old selection a few milliseconds after that.
@MainActor
final class EditorNavigationSelectionTests: XCTestCase {
    private let source = "first line\nsecond match\nthird match\nlast line"

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testJumpSurvivesFurtherUpdatesInTheSameTurn() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "second match")

        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, jump.target)
        XCTAssertEqual(document.selection, NSRange(location: 3, length: 0), "An update must not write the binding")

        for _ in 1 ... 2 {
            editor.update(document, jump.command)
            XCTAssertEqual(editor.selection, jump.target)
        }

        await drainMainQueue()
        XCTAssertEqual(document.selection, jump.target)
        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, jump.target)
    }

    func testJumpSurvivesAnUpdateThatReadsTheSelectionBeforeIt() async throws {
        let before = NSRange(location: 3, length: 0)
        let document = OpenDocument("a", text: source, selection: before)
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "second match")

        editor.update(document, jump.command)
        await drainMainQueue()
        XCTAssertEqual(document.selection, jump.target)
        editor.update(document, jump.command, reading: before)
        XCTAssertEqual(editor.selection, jump.target)

        await drainMainQueue()
        XCTAssertEqual(document.selection, jump.target)
        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, jump.target)
    }

    func testSecondJumpSurvivesAnUpdateThatReadsTheFirst() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let first = try document.jump(1, to: "second match"), second = try document.jump(2, to: "third match")

        editor.update(document, first.command)
        await drainMainQueue()
        editor.update(document, second.command, reading: NSRange(location: 3, length: 0))
        await drainMainQueue()
        editor.update(document, second.command, reading: first.target)
        XCTAssertEqual(editor.selection, second.target)

        await drainMainQueue()
        XCTAssertEqual(document.selection, second.target)
    }

    func testTypingSurvivesAnUpdateThatReadsTheSelectionBeforeIt() async throws {
        let before = NSRange(location: 3, length: 0), caret = NSRange(location: 4, length: 0)
        let document = OpenDocument(nil, text: source, selection: before)
        let editor = try Editor(showing: document)

        editor.textView.insertText("字", replacementRange: .notFound)
        XCTAssertEqual(document.selection, caret)
        editor.update(document, nil, reading: before)
        XCTAssertEqual(editor.selection, caret)

        await drainMainQueue()
        XCTAssertEqual(document.selection, caret)
    }

    func testLatestOfTwoJumpsInTheSameTurnSurvives() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let latest = try document.jump(2, to: "third match")

        try editor.update(document, document.jump(1, to: "second match").command)
        editor.update(document, latest.command)
        editor.update(document, latest.command)
        XCTAssertEqual(editor.selection, latest.target)

        await drainMainQueue()
        XCTAssertEqual(document.selection, latest.target)
        XCTAssertEqual(document.selectionWrites, 1)
        XCTAssertEqual(editor.selection, latest.target)
    }

    /// With two matches, a held ⌘G comes back to a match that the binding can still read from the time before.
    func testJumpBackSurvivesUpdatesThatReadItsTargetFromEarlier() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let back = try document.jump(1, to: "second match")
        editor.textView.textSelection = back.target
        editor.textView.textSelection = NSRange(location: 24, length: 11)

        editor.update(document, back.command, reading: back.target)
        editor.update(document, back.command, reading: back.target)
        await drainMainQueue()
        XCTAssertEqual(document.selection, back.target)

        editor.update(document, back.command)
        XCTAssertEqual(editor.selection, back.target)
    }

    func testSelectionMadeAfterAJumpWins() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "second match")
        let selected = NSRange(location: 1, length: 4)

        editor.update(document, jump.command)
        editor.textView.textSelection = selected
        XCTAssertEqual(document.selection, selected)
        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, selected)

        await drainMainQueue()
        XCTAssertEqual(document.selection, selected)
        XCTAssertEqual(editor.selection, selected)
    }

    func testTypingAfterAJumpKeepsItsCaret() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "second match")
        let caret = NSRange(location: jump.target.location + 1, length: 0)

        editor.update(document, jump.command)
        editor.textView.insertText("字", replacementRange: .notFound)
        XCTAssertEqual(document.text, "first line\n字\nthird match\nlast line")
        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, caret)

        await drainMainQueue()
        XCTAssertEqual(document.selection, caret)
        XCTAssertEqual(editor.selection, caret)
    }

    func testCompositionAfterAJumpKeepsItsCaret() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "second match")
        let caret = NSRange(location: jump.target.location + 2, length: 0)

        editor.update(document, jump.command)
        editor.compose("ㄊ")
        // An update during the composition waits for its end. The jump is still the latest command then.
        editor.update(document, jump.command)
        editor.compose("ㄊㄞˊㄨㄢ")
        editor.textView.insertText("台灣", replacementRange: .notFound)
        XCTAssertEqual(document.text, "first line\n台灣\nthird match\nlast line")
        XCTAssertEqual(editor.selection, caret)

        await finishDeferredUpdate()
        XCTAssertEqual(editor.selection, caret)
        XCTAssertEqual(document.selection, caret)
    }

    func testJumpDuringACompositionIsAppliedAfterIt() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 0, length: 0))
        let editor = try Editor(showing: document)
        editor.compose("ㄊㄞˊㄨㄢ")
        let jump = try document.jump(1, to: "second match")

        editor.update(document, jump.command)
        XCTAssertTrue(editor.textView.hasMarkedText())
        editor.textView.insertText("台灣", replacementRange: .notFound)
        await finishDeferredUpdate()

        XCTAssertEqual(document.text, "台灣" + source)
        XCTAssertEqual(editor.selection, jump.target)
        XCTAssertEqual(document.selection, jump.target)
    }

    func testJumpIntoAnotherDocumentSurvivesFurtherUpdatesInTheSameTurn() async throws {
        let first = OpenDocument("a", text: "short", selection: NSRange(location: 3, length: 0))
        let second = OpenDocument("b", text: source, selection: NSRange(location: 1, length: 0))
        let editor = try Editor(showing: first)
        let jump = try second.jump(1, to: "third match")

        editor.update(second, jump.command)
        editor.update(second, jump.command)
        XCTAssertEqual(editor.selection, jump.target)

        await drainMainQueue()
        XCTAssertEqual(second.selection, jump.target)
        XCTAssertEqual(first.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(editor.selection, jump.target)
    }

    func testAnotherDocumentInTheSameTurnGetsItsOwnSelection() async throws {
        let first = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let second = OpenDocument("b", text: source, selection: NSRange(location: 1, length: 0))
        let editor = try Editor(showing: first)
        let jump = try first.jump(1, to: "second match")

        editor.update(first, jump.command)
        editor.update(second, jump.command)
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))

        await drainMainQueue()
        XCTAssertEqual(first.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(second.selection, NSRange(location: 1, length: 0))
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))
    }

    func testNewBindingOfTheSameFileInTheSameTurnGetsItsOwnSelection() async throws {
        let closed = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let reopened = OpenDocument("a", text: source, selection: NSRange(location: 1, length: 0))
        let editor = try Editor(showing: closed)
        let jump = try closed.jump(1, to: "second match")

        editor.update(closed, jump.command)
        editor.update(reopened, jump.command)
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))

        await drainMainQueue()
        XCTAssertEqual(closed.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(reopened.selection, NSRange(location: 1, length: 0))
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))
    }

    func testDocumentsWithoutABindingIDGetTheirOwnSelection() async throws {
        let first = OpenDocument(nil, text: "short", selection: NSRange(location: 3, length: 0), isBound: false)
        let second = OpenDocument(nil, text: source, selection: NSRange(location: 1, length: 0), isBound: false)
        let editor = try Editor(showing: first)
        // The text ends before this selection, so the update sets another one and defers its write.
        first.selection = NSRange(location: 40, length: 0)

        editor.update(first, nil)
        XCTAssertEqual(editor.selection, NSRange(location: 5, length: 0))
        editor.update(second, nil)
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))

        await drainMainQueue()
        XCTAssertEqual(second.selection, NSRange(location: 1, length: 0))
        XCTAssertEqual(editor.selection, NSRange(location: 1, length: 0))
    }

    func testJumpWithoutABindingIDSurvivesReinstallation() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0), isBound: false)
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "second match")

        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, jump.target)
        editor.update(document, nil, reading: NSRange(location: 3, length: 0))
        XCTAssertEqual(editor.selection, jump.target)

        await drainMainQueue()
        XCTAssertEqual(document.selection, jump.target)
    }

    func testShorterTextInTheSameTurnClampsTheJump() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)
        let jump = try document.jump(1, to: "third match")
        let clamped = NSRange(location: jump.target.location, length: 5)

        editor.update(document, jump.command)
        document.replaceText(with: "first line\nsecond match\nthird")
        editor.update(document, jump.command)
        XCTAssertEqual(editor.selection, clamped)

        await drainMainQueue()
        XCTAssertEqual(document.selection, clamped)
        XCTAssertEqual(editor.selection, clamped)
    }

    func testDismantleAfterAJumpLeavesTheBindingAlone() async throws {
        let document = OpenDocument("a", text: source, selection: NSRange(location: 3, length: 0))
        let editor = try Editor(showing: document)

        try editor.update(document, document.jump(1, to: "second match").command)
        MarkdownTextView.dismantleNSView(editor.scrollView, coordinator: editor.coordinator)

        await drainMainQueue()
        XCTAssertEqual(document.selection, NSRange(location: 3, length: 0))
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func finishDeferredUpdate() async {
        for _ in 0 ..< 16 {
            await Task.yield()
        }
    }
}

/// A document as the app binds it: text, selection, identity and a source contract with its own binding ID.
/// An untitled document has no identity yet.
@MainActor
private final class OpenDocument {
    let identity: EditorDocumentIdentity?
    let bindingID = EditorDocumentBindingID()
    let isBound: Bool
    private(set) var text: String
    private(set) var revision = 0
    var selection: NSRange?
    private(set) var selectionWrites = 0
    /// What the binding still reads during an update that SwiftUI makes before it has taken over the latest write.
    var selectionReadByUpdate: NSRange?

    init(_ name: String?, text: String, selection: NSRange, isBound: Bool = true) {
        identity = name.map(EditorDocumentIdentity.init(rawValue:))
        self.isBound = isBound
        self.text = text
        self.selection = selection
    }

    func replaceText(with newText: String) {
        text = newText
        revision += 1
    }

    func jump(_ id: UInt64, to match: String) throws -> (command: EditorNavigationCommand, target: NSRange) {
        let target = (text as NSString).range(of: match), identity = try XCTUnwrap(identity)
        return (.navigate(EditorNavigationRequest(id: id, documentIdentity: identity, selection: target)), target)
    }

    func view(_ command: EditorNavigationCommand?) -> MarkdownTextView {
        MarkdownTextView(
            text: Binding(get: { self.text }, set: { self.text = $0 }),
            styledText: nil,
            selection: Binding(get: { self.selectionReadByUpdate ?? self.selection }, set: {
                self.selection = $0
                self.selectionWrites += 1
            }),
            showsLineNumbers: false,
            documentIdentity: identity,
            documentSourceContract: isBound ? contract : nil,
            navigationCommand: command
        )
    }

    private var contract: EditorDocumentSourceContract {
        EditorDocumentSourceContract(
            bindingID: bindingID,
            snapshot: { self.snapshot },
            lifecycle: { _ in },
            writer: { event in
                if case .activate = event { .activated(self.snapshot) } else { .released }
            },
            pendingSource: { _ in },
            publish: { publication in
                self.replaceText(with: publication.source)
                return .accepted(self.snapshot, sourceWasReconciled: false)
            }
        )
    }

    private var snapshot: EditorDocumentSourceSnapshot {
        EditorDocumentSourceSnapshot(source: text, revision: revision)
    }
}

@MainActor
private struct Editor {
    let scrollView: NSScrollView
    let textView: MarkdownSTTextView
    let coordinator: MarkdownTextViewCoordinator

    var selection: NSRange {
        textView.selectedRange()
    }

    init(showing document: OpenDocument) throws {
        let frame = NSRect(x: 0, y: 0, width: 560, height: 240)
        let view = document.view(nil)
        scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        coordinator = view.makeCoordinator()
        textView.text = document.text
        textView.textSelection = try XCTUnwrap(document.selection)
        textView.textDelegate = coordinator
        let window = EditorFindControllerTestSupport.registerWindowForTeardown(NSWindow(
            contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false
        ))
        window.contentView = scrollView
        window.makeKeyAndOrderFront(nil)
        view.updateRepresentedTextView(scrollView, coordinator: coordinator)
        XCTAssertTrue(window.makeFirstResponder(textView))
    }

    func update(_ document: OpenDocument, _ command: EditorNavigationCommand?, reading old: NSRange? = nil) {
        document.selectionReadByUpdate = old
        defer { document.selectionReadByUpdate = nil }
        document.view(command).updateRepresentedTextView(scrollView, coordinator: coordinator)
    }

    func compose(_ markedText: String) {
        let caret = NSRange(location: markedText.utf16.count, length: 0)
        textView.setMarkedText(markedText, selectedRange: caret, replacementRange: .notFound)
        XCTAssertTrue(textView.hasMarkedText())
    }
}
