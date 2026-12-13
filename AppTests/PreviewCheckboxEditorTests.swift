import AppKit
@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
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
        let session = DocumentSession(text: source, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: session, in: appState)
        let undoManager = try XCTUnwrap(editor.textView.undoManager)

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)

        // One publication from the editor, not a whole-text replacement App made itself.
        XCTAssertEqual(session.text, "- [ ] one\n- [x] two")
        XCTAssertEqual(session.version, 1)
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(Self.text(in: editor.textView), session.text)
        XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: 14, length: 0))
        XCTAssertTrue(undoManager.canUndo)

        undoManager.undo()
        XCTAssertEqual(session.text, source)
        XCTAssertEqual(Self.text(in: editor.textView), source)
        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(undoManager.canUndo)

        XCTAssertTrue(undoManager.canRedo)
        undoManager.redo()
        XCTAssertEqual(session.text, "- [ ] one\n- [x] two")
        XCTAssertEqual(Self.text(in: editor.textView), session.text)
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(undoManager.canRedo)
    }

    func testRefusalAfterASessionSwitchDoesNotApplyTheClickToEitherDocument() throws {
        let original = DocumentSession(text: source, fileKind: .markdown)
        let other = DocumentSession(text: "- [ ] uno\n- [ ] dos", fileKind: .markdown)
        let appState = AppState(shownSession: original, shouldRestoreLastOpenedFile: false)
        let editor = try mountEditor(for: original, in: appState)
        editor.proxy.attach(
            to: editor.textView,
            fileKind: .markdown,
            performCommand: { _ in },
            performReplacement: { _ in
                appState.setCurrentDocument(other)
                return false
            }
        )

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: original, editor: editor.proxy)

        XCTAssertTrue(appState.shownSession === other)
        XCTAssertEqual(other.text, "- [ ] uno\n- [ ] dos")
        XCTAssertEqual(original.text, source)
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
        defer { editor.textView.unmarkText() }

        appState.setTaskCheckbox(line: 2, checked: true, version: 0, in: session, editor: editor.proxy)

        XCTAssertEqual(session.text, "- [ ] one\n- [x] two")
        XCTAssertTrue(editor.textView.hasMarkedText())
        XCTAssertEqual(editor.textView.markedRange(), NSRange(location: end, length: 1))
        XCTAssertEqual(Self.text(in: editor.textView), source + "ㄊ")
    }

    // MARK: - Helpers

    private struct MountedEditor {
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator
        let proxy: EditorCommandProxy
    }

    /// The editor `DocumentEditor` mounts: App's binding and source contract, with the
    /// command proxy the preview's checkbox callback receives.
    private func mountEditor(for session: DocumentSession, in appState: AppState) throws -> MountedEditor {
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
        window.contentView = scrollView
        window.orderFront(nil)
        windows.append(window)
        representable.updateRepresentedTextView(scrollView, coordinator: coordinator)
        _ = window.makeFirstResponder(textView)
        textView.undoManager?.removeAllActions()
        XCTAssertTrue(appState.isEditorDocumentBindingInstalled(binding.id, session: session))
        return MountedEditor(textView: textView, coordinator: coordinator, proxy: proxy)
    }

    private static func text(in textView: MarkdownSTTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }
}
