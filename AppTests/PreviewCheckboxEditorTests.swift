import AppKit
@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
@testable import PreviewKit
import SwiftUI
import XCTest

/// A preview checkbox click is a native edit in the mounted editor only when that editor
/// holds the clicked document at the clicked revision and is idle. Otherwise App replaces
/// the text itself, and a fenced session takes no click at all.
@MainActor
final class PreviewCheckboxEditorTests: XCTestCase {
    private let source = "- [ ] one\n- [ ] two"
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows {
            window.isReleasedWhenClosed = false
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    func testMountedEditorTogglesTheCheckboxAsOneUndoStep() throws {
        try assertNativeToggle(source, line: 2, checked: true, expected: "- [ ] one\n- [x] two", caret: 14)
    }

    func testWebViewClickKeepsPreviewFocusUntilEditorUndoAndRedo() async throws {
        let session = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let preview = PreviewController()
        defer { preview.shutdownForTesting() }
        let editor = try mountEditor(for: session, in: appState, preview: preview)
        let window = try XCTUnwrap(editor.textView.window)
        let rendered = expectation(description: "Both tasks rendered")
        preview.renderCompletionObserver = { _ in rendered.fulfill() }
        preview.render(session.currentTextChange, for: session)
        await fulfillment(of: [rendered], timeout: 5)

        XCTAssertTrue(window.makeFirstResponder(preview.webView))
        let focus = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertTrue(focus === preview.webView || focus.isDescendant(of: preview.webView))
        let clicked = expectation(description: "Preview click published")
        preview.onCheckboxToggled = { line, checked, version, document in
            XCTAssertTrue(window.firstResponder === focus)
            appState.setTaskCheckbox(line: line, checked: checked, version: version, in: document, editor: editor.proxy)
            clicked.fulfill()
        }
        _ = try await preview.webView.evaluateJavaScriptReply(
            "document.querySelectorAll('input[data-task-checkbox]')[1].click()"
        )
        await fulfillment(of: [clicked], timeout: 5)
        XCTAssertTrue(window.firstResponder === focus)
        XCTAssertEqual(session.version, 1)
        XCTAssertEqual(session.text, "- [ ] one\n- [x] two")
        XCTAssertEqual(Self.text(in: editor.textView), session.text)

        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        XCTAssertTrue(window.firstResponder === editor.textView)
        XCTAssertTrue(window.firstResponder?.tryToPerform(NSSelectorFromString("undo:"), with: nil) == true)
        XCTAssertEqual(session.text, source)
        XCTAssertEqual(session.version, 2)
        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
        XCTAssertTrue(window.firstResponder?.tryToPerform(NSSelectorFromString("redo:"), with: nil) == true)
        XCTAssertEqual(session.text, "- [ ] one\n- [x] two")
        XCTAssertEqual(session.version, 3)
        XCTAssertEqual(Self.text(in: editor.textView), session.text)
        XCTAssertTrue(session.isDirty)
    }

    func testNestedTaskUndoRestoresTheOriginalTabWithoutChangingItsNeighbor() throws {
        let prefix = "- [ ] 🌿\u{2028}- [ ] embedded\r\n  1. > - ["
        try assertNativeToggle(
            prefix + "\t] task [ ] later",
            line: 2,
            checked: true,
            expected: prefix + "x] task [ ] later",
            caret: prefix.utf16.count + 1
        )
    }

    func testQuotedTaskPreservesCRLFAndRestoresUppercaseStateOnUndo() throws {
        let prefix = "前言😀\r\n> > 1. ["
        try assertNativeToggle(
            prefix + "X] quoted\r\n- [X] next\r\n",
            line: 2,
            checked: false,
            expected: prefix + " ] quoted\r\n- [X] next\r\n",
            caret: prefix.utf16.count + 1
        )
    }

    func testUnicodeSeparatorKeepsTheDecoyTaskOnThePreviousLine() throws {
        let prefix = "😀 first\u{2028}- [ ] decoy\n- ["
        try assertNativeToggle(
            prefix + " ] target\n- [ ] next",
            line: 2,
            checked: true,
            expected: prefix + "x] target\n- [ ] next",
            caret: prefix.utf16.count + 1
        )
    }

    func testInvalidStaleAndUnchangedClicksLeaveNoUndoStep() throws {
        let text = "text\u{2028}- [ ] decoy\n> - [X] done\n- [ ] todo\n- [y] invalid"
        let session = DocumentSession(text: text, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let undoManager = try XCTUnwrap(editor.textView.undoManager)
        let selection = NSRange(location: 1, length: 2)
        editor.textView.textSelection = selection

        for line in [0, 1, 2, 4, 5] {
            appState.setTaskCheckbox(line: line, checked: true, version: 0, in: session, editor: editor.proxy)
        }
        appState.setTaskCheckbox(line: 3, checked: false, version: 0, in: session, editor: editor.proxy)
        appState.setTaskCheckbox(line: 3, checked: true, version: 1, in: session, editor: editor.proxy)

        XCTAssertEqual(session.text, text)
        XCTAssertEqual(session.version, 0)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(Self.text(in: editor.textView), text)
        XCTAssertEqual(editor.textView.selectedRange(), selection)
        XCTAssertFalse(undoManager.canUndo)
        XCTAssertFalse(undoManager.canRedo)
    }

    func testRefusalAfterASessionSwitchDoesNotApplyTheClickToEitherDocument() throws {
        let original = DocumentSession(text: source, fileKind: .markdown)
        let other = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: original, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: original, in: appState)
        refuseReplacement(in: editor) {
            appState.setCurrentDocument(other)
        }

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: original, editor: editor.proxy)

        XCTAssertTrue(appState.shownSession === other)
        XCTAssertEqual(other.text, source)
        XCTAssertEqual(other.version, 0)
        XCTAssertEqual(original.text, source)
        XCTAssertEqual(original.version, 0)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
    }

    func testRefusalAfterSourceChangesBackDoesNotReplayAnOldClick() throws {
        let session = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        refuseReplacement(in: editor) { [source] in
            session.replaceText("intervening edit")
            session.replaceText(source)
        }

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)

        XCTAssertEqual(session.version, 2)
        XCTAssertEqual(session.text, source)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
    }

    func testRefusalAfterKeepMineFencesTheSessionDoesNotFallBack() throws {
        let url = URL(fileURLWithPath: "/tmp/plainsong-preview-checkbox-\(UUID().uuidString).md")
        let session = DocumentSession(text: source, url: url, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let stateURL = try XCTUnwrap(appState.sessionStateURL(for: session))
        defer { appState.deferredExternalChangeResolutions[stateURL] = nil }
        XCTAssertFalse(appState.isExternalSourceMutationFenced(for: session))
        refuseReplacement(in: editor) {
            appState.deferredExternalChangeResolutions[stateURL] = .keepMine
        }

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)

        XCTAssertTrue(appState.isExternalSourceMutationFenced(for: session))
        XCTAssertEqual(session.version, 0)
        XCTAssertEqual(session.text, source)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
    }

    /// The preview already shows B while the editor still holds A (its switch to B is
    /// deferred). Another window shows A, so A stays writable and A holds the same state
    /// character at the clicked offset: a native edit there would succeed. The click must
    /// land in B and leave A alone.
    func testEditorStillHoldingAnotherDocumentLeavesItAndTheClickLandsInTheShownOne() throws {
        let documentA = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: documentA, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: documentA, in: appState)
        let sibling = appState.makeSiblingFacade(admitsFileOperations: true)
        sibling.shownSession = documentA
        let documentB = DocumentSession(text: "- [ ] uno\n- [ ] dos", fileKind: .markdown)
        appState.setCurrentDocument(documentB)
        // The editor view registers B's binding as it prepares B.
        _ = appState.editorDocumentBinding(for: documentB)

        appState.setTaskCheckbox(
            line: 2,
            checked: true,
            version: documentB.version,
            in: documentB,
            editor: editor.proxy
        )

        XCTAssertEqual(documentB.text, "- [ ] uno\n- [x] dos")
        XCTAssertEqual(documentA.text, source)
        XCTAssertEqual(documentA.version, 0)
        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
        XCTAssertTrue(sibling.shownSession === documentA)
    }

    func testFencedSessionTakesNoClick() throws {
        let url = URL(fileURLWithPath: "/tmp/plainsong-preview-checkbox-\(UUID().uuidString).md")
        let session = DocumentSession(text: source, url: url, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let stateURL = try XCTUnwrap(appState.sessionStateURL(for: session))
        appState.deferredExternalChangeResolutions[stateURL] = .reload
        defer { appState.deferredExternalChangeResolutions[stateURL] = nil }
        XCTAssertTrue(appState.isExternalSourceMutationFenced(for: session))

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)

        XCTAssertEqual(session.text, source)
        XCTAssertEqual(session.version, 0)
        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertFalse(editor.textView.undoManager?.canUndo == true)
    }

    /// Zhuyin composition in the editor: the editor refuses, its marked text stays intact,
    /// and App still applies the click to the session.
    func testCompositionLeavesTheEditorAloneAndTheClickStillLands() throws {
        let session = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let end = (source as NSString).length
        editor.textView.textSelection = NSRange(location: end, length: 0)
        editor.textView.setMarkedText(
            "ㄊ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: .notFound
        )
        XCTAssertTrue(editor.textView.hasMarkedText())

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)

        XCTAssertEqual(session.text, "- [ ] one\n- [x] two")
        XCTAssertEqual(session.version, 1)
        editor.representable.updateRepresentedTextView(editor.scrollView, coordinator: editor.coordinator)
        XCTAssertTrue(editor.textView.hasMarkedText())
        XCTAssertEqual(editor.textView.markedRange(), NSRange(location: end, length: 1))
        XCTAssertEqual(Self.text(in: editor.textView), source + "ㄊ")
        XCTAssertTrue(editor.coordinator.hasPendingWriterLease)

        editor.textView.insertText("臺", replacementRange: .notFound)
        XCTAssertFalse(editor.textView.hasMarkedText())
        XCTAssertEqual(session.text, "- [ ] one\n- [x] two臺")
        XCTAssertEqual(session.version, 2)
        editor.representable.updateRepresentedTextView(editor.scrollView, coordinator: editor.coordinator)
        XCTAssertEqual(Self.text(in: editor.textView), "- [ ] one\n- [x] two臺")
        XCTAssertEqual(session.text, Self.text(in: editor.textView))
        XCTAssertEqual(editor.coordinator.currentInstalledSourceSnapshot?.revision, session.version)
        XCTAssertFalse(editor.coordinator.hasPendingWriterLease)
    }

    /// The click changes App's source while the composition keeps its old base. Typing after
    /// the composition is cancelled used to merge at the last caret, which installed the new
    /// source, and then write the other carets at their old offsets.
    func testTypingAtSeveralCaretsAfterACompositionCancelledPastAClickIsRefusedWhole() throws {
        let session = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let view = editor.textView
        view.textLayoutManager.textSelections = try [0, 10, 19].map { offset in
            let range = NSRange(location: offset, length: 0)
            return try NSTextSelection(
                range: XCTUnwrap(NSTextRange(range, in: view.textContentManager)),
                affinity: .downstream, granularity: .character
            )
        }
        view.setMarkedText("ㄊ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)
        let checked = "- [ ] one\n- [x] two"
        XCTAssertEqual(session.text, checked)
        view.unmarkText()
        XCTAssertEqual(Self.text(in: view), source)

        view.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(session.text, checked)
        XCTAssertEqual(Self.text(in: view), checked)
        XCTAssertFalse(editor.coordinator.hasPendingWriterLease)

        view.insertText("!", replacementRange: NSRange(location: 19, length: 0))
        XCTAssertEqual(session.text, checked + "!")
        XCTAssertEqual(Self.text(in: view), checked + "!")
    }
}

private extension PreviewCheckboxEditorTests {
    struct MountedEditor {
        let representable: MarkdownTextView
        let scrollView: NSScrollView
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator
        let proxy: EditorCommandProxy
    }

    func assertNativeToggle(
        _ source: String,
        line: Int,
        checked: Bool,
        expected: String,
        caret: Int
    ) throws {
        let session = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let undoManager = try XCTUnwrap(editor.textView.undoManager)

        appState.setTaskCheckbox(line: line, checked: checked, version: 0, in: session, editor: editor.proxy)

        // One publication from the editor, not a whole-text replacement App made itself.
        XCTAssertEqual(session.text, expected)
        XCTAssertEqual(session.version, 1)
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(Self.text(in: editor.textView), session.text)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: caret, length: 0))
        XCTAssertTrue(undoManager.canUndo)

        undoManager.undo()
        XCTAssertEqual(session.text, source)
        XCTAssertEqual(session.version, 2)
        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(undoManager.canUndo)

        XCTAssertTrue(undoManager.canRedo)
        undoManager.redo()
        XCTAssertEqual(session.text, expected)
        XCTAssertEqual(session.version, 3)
        XCTAssertEqual(Self.text(in: editor.textView), session.text)
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(undoManager.canRedo)
    }

    func refuseReplacement(in editor: MountedEditor, after action: @escaping () -> Void) {
        editor.proxy.attach(
            to: editor.textView,
            fileKind: .markdown,
            performCommand: { _ in },
            performReplacement: { _ in
                action()
                return false
            }
        )
    }

    /// The editor `DocumentEditor` mounts: App's binding and source contract, with the
    /// command proxy the preview's checkbox callback receives.
    func mountEditor(
        for session: DocumentSession, in appState: AppState, preview: PreviewController? = nil
    ) throws -> MountedEditor {
        let binding = appState.editorDocumentBinding(for: session)
        let proxy = EditorCommandProxy()
        let frame = NSRect(x: 0, y: 0, width: 640, height: 240)
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        textView.text = session.text
        textView.textSelection = NSRange(location: 0, length: 0)
        let representable = MarkdownTextView(
            text: binding.text,
            styledText: nil,
            selection: .constant(NSRange(location: 0, length: 0)),
            showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "preview-checkbox-\(UUID().uuidString)"),
            documentBindingID: binding.id,
            onDocumentBindingLifecycle: binding.onLifecycle,
            documentSourceContract: binding.sourceContract,
            commandProxy: proxy
        )
        let coordinator = representable.makeCoordinator()
        textView.textDelegate = coordinator
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        if let preview {
            let panes = NSStackView(views: [scrollView, preview.webView])
            panes.distribution = .fillEqually
            window.contentView = panes
        } else {
            window.contentView = scrollView
        }
        window.orderFront(nil)
        windows.append(window)
        representable.updateRepresentedTextView(scrollView, coordinator: coordinator)
        _ = window.makeFirstResponder(textView)
        textView.undoManager?.removeAllActions()
        XCTAssertTrue(appState.isEditorDocumentBindingInstalled(binding.id, session: session))
        return MountedEditor(
            representable: representable, scrollView: scrollView, textView: textView, coordinator: coordinator,
            proxy: proxy
        )
    }

    static func text(in textView: MarkdownSTTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }
}
