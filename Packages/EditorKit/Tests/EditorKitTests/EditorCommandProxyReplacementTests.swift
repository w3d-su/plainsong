import AppKit
@testable import EditorKit
import Foundation
import STTextView
import XCTest

/// A preview checkbox click reaches the editor through `EditorCommandProxy.replace` as a
/// native edit, instead of a whole-source assignment that reset the editor's layout. The
/// editor takes it only for the document and revision it holds, and only while idle.
@MainActor
final class EditorCommandProxyReplacementTests: XCTestCase {
    private let source = "- [ ] one\n- [ ] two"
    /// The state character of the second task.
    private let secondState = NSRange(location: 13, length: 1)

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testReplacementIsAnUndoableEditWithTheCaretAfterIt() throws {
        let editor = try makeEditor()
        let undoManager = try XCTUnwrap(editor.textView.undoManager)

        XCTAssertTrue(editor.proxy.replace(request(in: editor)))

        XCTAssertEqual(viewText(editor), "- [ ] one\n- [x] two")
        XCTAssertEqual(editor.model.source, "- [ ] one\n- [x] two")
        XCTAssertEqual(editor.model.revision, 1)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 14, length: 0))
        XCTAssertTrue(undoManager.canUndo)
        undoManager.undo()
        XCTAssertEqual(viewText(editor), source)
        XCTAssertEqual(editor.model.source, source)
        XCTAssertFalse(undoManager.canUndo)
    }

    /// A typed character, the click, and another typed character are three undo steps.
    func testReplacementIsItsOwnUndoStepBetweenTyping() throws {
        let end = (source as NSString).length
        let editor = try makeEditor(selection: NSRange(location: end, length: 0))
        let undoManager = try XCTUnwrap(editor.textView.undoManager)
        try typeKey("a", keyCode: 0, in: editor.textView)
        XCTAssertEqual(editor.model.source, source + "a")

        XCTAssertTrue(editor.proxy.replace(request(in: editor)))
        editor.textView.textSelection = NSRange(location: end + 1, length: 0)
        try typeKey("b", keyCode: 11, in: editor.textView)
        XCTAssertEqual(viewText(editor), "- [ ] one\n- [x] twoab")

        undoManager.undo()
        XCTAssertEqual(viewText(editor), "- [ ] one\n- [x] twoa")
        undoManager.undo()
        XCTAssertEqual(viewText(editor), "- [ ] one\n- [ ] twoa")
        undoManager.undo()
        XCTAssertEqual(viewText(editor), source)
        XCTAssertEqual(editor.model.source, source)
    }

    func testReplacementRefusesTextTheEditorDoesNotHold() throws {
        let selection = NSRange(location: 2, length: 0)
        let editor = try makeEditor(selection: selection)
        let mismatches: [(range: NSRange, expected: String)] = [
            (secondState, "x"),
            (NSRange(location: 13, length: 2), " "),
            (NSRange(location: 19, length: 1), " "),
            (NSRange(location: 30, length: 1), " "),
            (NSRange(location: 13, length: -1), " "),
            (NSRange(location: -1, length: 1), " "),
            (NSRange(location: NSNotFound, length: 1), " "),
        ]
        for mismatch in mismatches {
            let refused = !editor.proxy.replace(request(
                mismatch.range,
                expecting: mismatch.expected,
                in: editor
            ))
            XCTAssertTrue(refused, "\(mismatch.range)")
        }
        assertUntouched(editor, selection: selection)
    }

    /// The editor still holds this document while App asks for another one (a deferred
    /// switch), or App read an older revision: nothing is written, no writer is activated.
    func testReplacementRefusesAnotherDocumentOrRevision() throws {
        let editor = try makeEditor()
        let activations = editor.model.writerActivations

        XCTAssertFalse(editor.proxy.replace(request(bindingID: EditorDocumentBindingID(), in: editor)))
        XCTAssertFalse(editor.proxy.replace(request(revision: 1, in: editor)))

        assertUntouched(editor)
        XCTAssertEqual(editor.model.writerActivations, activations)
    }

    func testIdenticalReplacementRefusesBeforeWriterActivation() throws {
        let editor = try makeEditor()
        let activations = editor.model.writerActivations
        let unchanged = EditorTextReplacement(
            bindingID: editor.model.bindingID,
            revision: editor.model.revision,
            range: secondState,
            expected: " ",
            replacement: " "
        )

        XCTAssertFalse(editor.proxy.replace(unchanged))

        assertUntouched(editor)
        XCTAssertEqual(editor.model.writerActivations, activations)
        XCTAssertTrue(editor.model.publications.isEmpty)
    }

    func testWriterActivationChangingOnlyTheNativeCharacterRefusesTheClick() throws {
        let selection = NSRange(location: 2, length: 0)
        let editor = try makeEditor(selection: selection)
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: editor.textView))
        let click = request(in: editor)
        let activations = editor.model.writerActivations
        editor.model.onWriterActivation = {
            storage.replaceCharacters(in: click.range, with: "X")
        }
        defer { editor.model.onWriterActivation = nil }

        XCTAssertFalse(editor.proxy.replace(click))

        XCTAssertEqual(editor.model.writerActivations, activations + 1)
        XCTAssertEqual(viewText(editor), "- [ ] one\n- [X] two")
        XCTAssertEqual(editor.model.source, source)
        XCTAssertEqual(editor.model.revision, 0)
        XCTAssertTrue(editor.model.publications.isEmpty)
        XCTAssertEqual(editor.textView.selectedRange(), selection)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
    }

    func testWriterSynchronizationToNewRevisionRefusesSameTextClick() throws {
        let editor = try makeEditor()
        let click = request(in: editor)
        editor.model.revision += 1

        XCTAssertFalse(editor.proxy.replace(click))

        XCTAssertEqual(viewText(editor), source)
        XCTAssertEqual(editor.model.source, source)
        XCTAssertEqual(editor.model.revision, 1)
        XCTAssertTrue(editor.model.publications.isEmpty)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
    }

    func testDelayedClickRefusesAProjectedEditorBeforeWriterActivation() throws {
        let editor = try makeEditor()
        let activations = editor.model.writerActivations
        XCTAssertTrue(editor.textView.setWYSIWYGZeroWidthFoldingEnabled(true))

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))

        assertUntouched(editor)
        XCTAssertEqual(editor.model.writerActivations, activations)
    }

    /// Zhuyin composition: the editor refuses and its marked text stays intact.
    func testReplacementRefusesDuringComposition() throws {
        let end = (source as NSString).length
        let editor = try makeEditor(selection: NSRange(location: end, length: 0))
        editor.textView.setMarkedText(
            "ㄊ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: .notFound
        )
        XCTAssertTrue(editor.textView.hasMarkedText())
        let publications = editor.model.publications

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))

        XCTAssertTrue(editor.textView.hasMarkedText())
        XCTAssertEqual(editor.textView.markedRange(), NSRange(location: end, length: 1))
        XCTAssertEqual(viewText(editor), source + "ㄊ")
        XCTAssertEqual(editor.model.publications, publications)
    }

    /// An asynchronous insert (an image drop) holds the writer lease until it lands.
    func testReplacementRefusesWhileAnAsynchronousInsertHoldsTheWriter() throws {
        let editor = try makeEditor()
        XCTAssertTrue(editor.coordinator.beginAsynchronousTextMutationLease(in: editor.textView))

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))
        assertUntouched(editor)

        editor.coordinator.endAsynchronousTextMutationLease()
        XCTAssertTrue(editor.proxy.replace(request(in: editor)))
    }

    func testReplacementRefusesAReadOnlyEditorWithoutMovingTheCaret() throws {
        let selection = NSRange(location: 2, length: 0)
        let editor = try makeEditor(selection: selection)
        editor.textView.isEditable = false

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))
        assertUntouched(editor, selection: selection)
    }

    func testRefusedNativeInsertionKeepsTheSelection() throws {
        let selection = NSRange(location: 6, length: 3)
        let editor = try makeEditor(selection: selection)
        let refusing = RefusingTextDelegate()
        editor.textView.textDelegate = refusing

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))

        XCTAssertEqual(refusing.refusals, 1)
        assertUntouched(editor, selection: selection)
    }

    /// App rejected the publication and the editor restored its source: not reported as
    /// applied, so App falls back to its own replacement, and no undo step is left for it
    /// to follow (the single Replace contract).
    func testRejectedPublicationIsNotReportedAsAppliedAndLeavesNoUndoStep() throws {
        let selection = NSRange(location: 6, length: 3)
        let editor = try makeEditor(selection: selection)
        let undoManager = try XCTUnwrap(editor.textView.undoManager)
        editor.model.rejectsPublications = true

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))

        assertUntouched(editor, selection: selection)
        XCTAssertFalse(undoManager.canRedo)
        XCTAssertTrue(undoManager.isUndoRegistrationEnabled)
    }

    func testRejectedLongerReplacementAtEndKeepsTheOriginalCaret() throws {
        let selection = NSRange(location: 2, length: 0)
        let editor = try makeEditor(selection: selection)
        editor.model.rejectsPublications = true
        let replacement = EditorTextReplacement(
            bindingID: editor.model.bindingID,
            revision: editor.model.revision,
            range: NSRange(location: (source as NSString).length - 1, length: 1),
            expected: "o",
            replacement: "other"
        )

        XCTAssertFalse(editor.proxy.replace(replacement))
        assertUntouched(editor, selection: selection)
    }

    func testUnconfirmedReplacementClampsSelectionToTheReconciledSource() throws {
        let editor = try makeEditor(selection: NSRange(location: 6, length: 3))
        editor.model.reconcilesPublication = { _ in "- [ ] on" }

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))

        XCTAssertEqual(viewText(editor), "- [ ] on")
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 6, length: 2))
    }

    /// After a rejected click, the next Undo reaches the typing before it.
    func testRejectedPublicationKeepsPriorUndoHistory() throws {
        let end = (source as NSString).length
        let editor = try makeEditor(selection: NSRange(location: end, length: 0))
        let undoManager = try XCTUnwrap(editor.textView.undoManager)
        try typeKey("a", keyCode: 0, in: editor.textView)
        XCTAssertEqual(editor.model.source, source + "a")
        editor.model.rejectsPublications = true
        let selection = editor.textView.selectedRange()

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))
        XCTAssertEqual(viewText(editor), source + "a")
        XCTAssertEqual(editor.textView.selectedRange(), selection)

        editor.model.rejectsPublications = false
        undoManager.undo()
        XCTAssertEqual(viewText(editor), source)
        XCTAssertEqual(editor.model.source, source)
        XCTAssertFalse(undoManager.canUndo)
    }

    func testDetachedProxyRefusesSoTheCallerFallsBack() throws {
        let editor = try makeEditor()
        editor.coordinator.detachCommandProxy(from: editor.textView)

        XCTAssertFalse(editor.proxy.replace(request(in: editor)))
        assertUntouched(editor)
    }
}

private extension EditorCommandProxyReplacementTests {
    struct Editor {
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator
        let model: EditorReplaceBatchSpikeSupport.Model
        let proxy: EditorCommandProxy
    }

    /// A windowed editor with an App-style source contract, as `DocumentEditor` mounts it.
    func makeEditor(selection: NSRange = NSRange(location: 0, length: 0)) throws -> Editor {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source, selection: selection)
        let proxy = EditorCommandProxy()
        fixture.coordinator.attachCommandProxy(proxy, to: fixture.textView)
        return Editor(
            textView: fixture.textView,
            coordinator: fixture.coordinator,
            model: fixture.model,
            proxy: proxy
        )
    }

    /// Checks the second task by default, for the document and revision the editor holds.
    func request(
        _ range: NSRange? = nil,
        expecting expected: String = " ",
        bindingID: EditorDocumentBindingID? = nil,
        revision: Int? = nil,
        in editor: Editor
    ) -> EditorTextReplacement {
        EditorTextReplacement(
            bindingID: bindingID ?? editor.model.bindingID,
            revision: revision ?? editor.model.revision,
            range: range ?? secondState,
            expected: expected,
            replacement: "x"
        )
    }

    func assertUntouched(
        _ editor: Editor,
        selection: NSRange = NSRange(location: 0, length: 0),
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(viewText(editor), source, file: file, line: line)
        XCTAssertEqual(editor.model.source, source, file: file, line: line)
        XCTAssertEqual(editor.model.revision, 0, file: file, line: line)
        XCTAssertEqual(editor.textView.selectedRange(), selection, file: file, line: line)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true, file: file, line: line)
    }

    func viewText(_ editor: Editor) -> String {
        EditorReplaceBatchSpikeSupport.viewText(in: editor.textView)
    }

    /// A real key event, so STTextView treats the insert as typing and coalesces it.
    func typeKey(_ character: String, keyCode: UInt16, in textView: STTextView) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: keyCode
        ))
        textView.keyDown(with: event)
    }
}
