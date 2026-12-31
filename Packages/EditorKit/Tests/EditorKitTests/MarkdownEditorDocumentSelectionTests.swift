import AppKit
@testable import EditorKit
import SwiftUI
import XCTest

/// A window keeps its editor view when it shows another document. Each document has its own selection there:
/// with a shared one, the next key after a switch replaces the word selected in the file before it.
@MainActor
final class MarkdownEditorDocumentSelectionTests: XCTestCase {
    private let start = NSRange(location: 0, length: 0)
    private let word = NSRange(location: 4, length: 3)

    func testEachDocumentKeepsItsOwnSelection() async throws {
        let model = Model()
        let editor = try await Editor(model)
        defer { editor.window.close() }

        editor.textView.textSelection = word
        try await editor.show(1)
        XCTAssertEqual(editor.textView.selectedRange(), start)
        editor.textView.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(model.documents[1].text, "Xabc SUN def")

        try await editor.show(0)
        XCTAssertEqual(editor.textView.selectedRange(), word)
        XCTAssertEqual(model.documents[0].text, "abc hit def")
        try await editor.show(1)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 1, length: 0))
    }

    func testJumpThenSameTurnSwitchProtectsFirstInputAndRestoresJumpSelection() async throws {
        let model = Model()
        let editor = try await Editor(model)
        defer { editor.window.close() }

        let jump = model.jump(1, into: 0, to: word)
        model.command = jump
        editor.updateSynchronously()
        XCTAssertEqual(editor.textView.selectedRange(), word)

        model.shown = 1
        model.command = nil
        // Keep the model changes in one turn, then wait for the hosting view to install the
        // destination document before asserting the native selection.
        try await editor.update()
        XCTAssertEqual(editor.textView.selectedRange(), start)

        editor.textView.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(model.documents[1].text, "Xabc SUN def")
        XCTAssertEqual(model.documents[0].text, "abc hit def")

        try await editor.show(0)
        XCTAssertEqual(editor.textView.selectedRange(), word)
    }

    /// The editor holds the first document until its composition ends, so its text and caret are written after
    /// the switch. The commit leaves the caret where the composition had it.
    func testACompositionCommittedAfterTheSwitchLeavesTheShownDocumentAlone() async throws {
        try await commitACompositionAfterTheSwitch(waiting: .zero)
    }

    /// Here the shown document's highlight is ready, and the editor refuses it because it still composes.
    func testACompositionThatOutlastsTheShownDocumentsHighlightLeavesItAlone() async throws {
        try await commitACompositionAfterTheSwitch(waiting: .milliseconds(500))
    }

    /// App refuses the edit, for example because another window became the writer. The editor puts the old
    /// text back and asks for its highlight, although it is not shown any more.
    func testACompositionRefusedAfterTheSwitchLeavesTheShownDocumentAlone() async throws {
        try await commitACompositionAfterTheSwitch(waiting: .zero, refused: true)
        try await commitACompositionAfterTheSwitch(waiting: .milliseconds(500), refused: true)
    }

    private func commitACompositionAfterTheSwitch(waiting: Duration, refused: Bool = false) async throws {
        let model = Model()
        model.refusesEditsOfTheFirst = refused
        model.presentation = .inlineFoldRevealWithLinkFolding
        // Longer than the second document. A visible range outside the last request asks for a new one, and
        // that would hide a lost request.
        model.documents[0].text = "abc hit def ghi jkl"
        model.documents[1].text = "abc SUN **def**"
        let editor = try await Editor(model)
        defer { editor.window.close() }
        let textView = editor.textView

        textView.textSelection = NSRange(location: 4, length: 0)
        textView.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        model.shown = 1
        try await editor.update()
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(editor.coordinator.installedDocument.installedBindingID, model.documents[0].id)
        try await Task.sleep(for: waiting)
        textView.insertText("中", replacementRange: .notFound)

        try await editor.waitForInstallation(of: 1)
        XCTAssertEqual(textView.selectedRange(), start)
        let first = refused ? "abc hit def ghi jkl" : "abc 中hit def ghi jkl"
        XCTAssertEqual(model.documents.map(\.text), [first, "abc SUN **def**"])
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        try await waitUntil("the shown document is highlighted") {
            storage.attribute(WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute, at: 8, effectiveRange: nil) != nil
        }

        try await editor.show(0)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 5, length: 0))
    }

    /// A document shown for the first time starts at 0. That must not replace the target of a jump into it.
    func testAJumpIntoADocumentShownForTheFirstTimeKeepsItsTarget() async throws {
        let model = Model()
        model.command = model.jump(1, into: 0, to: word)
        let editor = try await Editor(model)
        defer { editor.window.close() }
        try await waitUntil("the first jump of the window is applied") { editor.textView.selectedRange() == word }
        for _ in 1 ... 3 {
            try await editor.update()
            XCTAssertEqual(editor.textView.selectedRange(), word)
        }

        let last = NSRange(location: 8, length: 3)
        model.command = model.jump(2, into: 1, to: last)
        model.shown = 1
        for _ in 1 ... 3 {
            try await editor.update()
            XCTAssertEqual(editor.textView.selectedRange(), last)
        }

        try await editor.show(0)
        XCTAssertEqual(editor.textView.selectedRange(), word)
    }

    func testShorterTextInTheSameDocumentClampsItsSelection() async throws {
        let model = Model()
        let editor = try await Editor(model)
        defer { editor.window.close() }

        editor.textView.textSelection = word
        model.documents[0].text = "abc h"
        try await editor.waitForInstallation(of: 0)
        try await editor.update()
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 4, length: 1))
    }

    func testAViewWithoutABindingIDHasOneSelection() {
        var selections = EditorDocumentSelections()
        XCTAssertNil(selections[nil], "Without a value the editor keeps the selection that it has")
        selections[nil] = word

        let document = EditorDocumentBindingID()
        XCTAssertEqual(selections[document], start)
        selections[document] = NSRange(location: 9, length: 0)
        XCTAssertEqual(selections[nil], word)
        XCTAssertEqual(selections[document], NSRange(location: 9, length: 0))
    }

    private struct Document {
        let id = EditorDocumentBindingID()
        let identity: EditorDocumentIdentity
        var text: String
    }

    private final class Model: ObservableObject {
        @Published var documents = [
            Document(identity: EditorDocumentIdentity(rawValue: "a.md"), text: "abc hit def"),
            Document(identity: EditorDocumentIdentity(rawValue: "b.md"), text: "abc SUN def"),
        ]
        @Published var shown = 0
        @Published var command: EditorNavigationCommand?
        @Published var updates = 0
        var presentation = MarkdownEditorDevelopmentPresentation.source
        var refusesEditsOfTheFirst = false

        var sourceContract: EditorDocumentSourceContract? {
            guard refusesEditsOfTheFirst, shown == 0 else { return nil }
            let snapshot = EditorDocumentSourceSnapshot(source: documents[0].text, revision: 1)
            return EditorDocumentSourceContract(
                bindingID: documents[0].id,
                snapshot: { snapshot },
                lifecycle: { _ in },
                writer: { event in
                    if case .activate = event { return .activated(snapshot) }
                    return .released
                },
                pendingSource: { _ in },
                publish: { _ in .rejected(snapshot) }
            )
        }

        func jump(_ id: UInt64, into index: Int, to target: NSRange) -> EditorNavigationCommand {
            .navigate(EditorNavigationRequest(
                id: id, documentIdentity: documents[index].identity, selection: target
            ))
        }
    }

    private struct Host: View {
        @ObservedObject var model: Model

        var body: some View {
            MarkdownEditorView(
                text: $model.documents[model.shown].text,
                fileKind: .markdown,
                appearanceID: String(model.updates),
                documentIdentity: model.documents[model.shown].identity,
                documentBindingID: model.documents[model.shown].id,
                onDocumentBindingLifecycle: { _ in },
                documentSourceContract: model.sourceContract,
                navigationCommand: model.command,
                _developmentPresentation: model.presentation
            )
        }
    }

    @MainActor
    private struct Editor {
        let model: Model
        let window: NSWindow
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator

        init(_ model: Model) async throws {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let hostingView = NSHostingView(rootView: Host(model: model))
            window.contentView = hostingView
            hostingView.layoutSubtreeIfNeeded()
            try await waitUntil("the editor is installed") { Self.editor(in: hostingView) != nil }
            let textView = try XCTUnwrap(Self.editor(in: hostingView))
            self.model = model
            self.window = window
            self.textView = textView
            coordinator = try XCTUnwrap(textView.textDelegate as? MarkdownTextViewCoordinator)
            XCTAssertTrue(window.makeFirstResponder(textView))
        }

        func show(_ index: Int) async throws {
            model.shown = index
            try await waitForInstallation(of: index)
        }

        func waitForInstallation(of index: Int) async throws {
            try await waitUntil("document \(index) is installed") {
                coordinator.installedDocument.installedBindingID == model.documents[index].id
                    && textView.text == model.documents[index].text
            }
        }

        /// The layout makes SwiftUI update the editor at once, so updates in a row can share a main turn,
        /// as they do in the app.
        func update() async throws {
            let prepared = coordinator.preparedDocumentTransitionGeneration ?? 0
            model.updates += 1
            window.contentView?.layoutSubtreeIfNeeded()
            try await waitUntil("the editor is updated") {
                (coordinator.preparedDocumentTransitionGeneration ?? 0) > prepared
            }
        }

        func updateSynchronously() {
            model.updates += 1
            window.contentView?.layoutSubtreeIfNeeded()
        }

        private static func editor(in view: NSView) -> MarkdownSTTextView? {
            if let editor = view as? MarkdownSTTextView {
                return editor
            }
            for subview in view.subviews {
                if let editor = editor(in: subview) {
                    return editor
                }
            }
            return nil
        }
    }
}

@MainActor
private func waitUntil(_ description: String, _ isDone: () -> Bool) async throws {
    for _ in 0 ..< 500 {
        if isDone() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("timed out waiting until \(description)")
    throw CancellationError()
}
