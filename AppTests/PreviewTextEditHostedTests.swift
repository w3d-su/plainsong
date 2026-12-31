import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
@testable import PreviewKit
import WebKit
import XCTest

/// Text edits planned in the preview, in the production `WorkspaceWindow`
/// (`docs/preview-text-editing-design.md` §2.7, gates PT2, PT3 and PT5). The tests hand
/// the message to the controller as the bridge would, so the page's timing plays no part.
@MainActor
extension EditorFindHostedGateTests {
    /// Ten keystrokes planned on one render are one step of the editor's undo stack, and
    /// the undo ends their chain.
    func testPreviewTextEditsAreWrittenThroughTheEditorAsOneUndoStep() async throws {
        let hosted = try await makePreviewTextEditHost()
        let (controller, session, editor) = (hosted.controller, hosted.session, hosted.editor)
        controller.setTextEditingEnabled(true)
        let source = session.text
        let insertion = (source as NSString).range(of: "Hello").upperBound

        // The edits are typed in the preview, so it has the focus and keeps it.
        XCTAssertTrue(hosted.window.makeFirstResponder(controller.webView))
        let base = try await settledRender(of: controller, session: session)
        for index in 0 ..< 10 {
            controller.receive(.textEdited(TextEditedPayload(
                renderID: base.renderID, version: base.version, sequence: index + 1,
                offset: insertion + index, length: 0, replacement: "\(index)", expected: ""
            )))
        }
        XCTAssertEqual(session.text, "# Title\n\nHello0123456789\n")
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(
            hosted.window.firstResponder === controller.webView,
            "The write does not move focus to the editor"
        )
        try await waitForPreviewToShow("Hello0123456789", in: controller)

        editor.undoManager?.undo()
        XCTAssertEqual(session.text, source)
        XCTAssertFalse(editor.undoManager?.canUndo == true)

        // The undo is a change the chain did not make: its next edit is refused, changes
        // nothing, and leaves no undo step.
        controller.receive(.textEdited(TextEditedPayload(
            renderID: base.renderID, version: base.version, sequence: 11,
            offset: insertion, length: 0, replacement: "!", expected: ""
        )))
        XCTAssertEqual(session.text, source)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
    }

    /// Undo asked for while the preview has the focus reaches the editor's stack
    /// (gate PT5), through the responder chain the Edit menu uses.
    func testUndoAndRedoFromTheFocusedPreviewUndoSourceEdits() async throws {
        let hosted = try await makePreviewTextEditHost()
        let (controller, session) = (hosted.controller, hosted.session)
        let source = session.text
        let insertion = (source as NSString).range(of: "Hello").upperBound
        controller.setTextEditingEnabled(true)
        XCTAssertTrue(hosted.window.makeFirstResponder(controller.webView))

        let base = try await settledRender(of: controller, session: session)
        for (index, character) in ["a", "b"].enumerated() {
            controller.receive(.textEdited(TextEditedPayload(
                renderID: base.renderID, version: base.version, sequence: index + 1,
                offset: insertion + index, length: 0, replacement: character, expected: ""
            )))
        }
        XCTAssertEqual(session.text, "# Title\n\nHelloab\n")

        // The Edit menu's items, as the focused preview validates them: the editor's stack.
        let editorUndo = try XCTUnwrap(hosted.editor.undoManager)
        let host = try XCTUnwrap(controller.webView.superview as? PreviewWebHostView)
        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        XCTAssertTrue(host.validateUserInterfaceItem(undoItem))
        XCTAssertEqual(undoItem.title, editorUndo.undoMenuItemTitle)
        XCTAssertFalse(host.validateUserInterfaceItem(redoItem))

        XCTAssertEqual(hosted.window.firstResponder?.tryToPerform(Selector(("undo:")), with: nil), true)
        XCTAssertEqual(session.text, source, "The typed run is undone as one step")
        XCTAssertTrue(host.validateUserInterfaceItem(redoItem))
        XCTAssertEqual(redoItem.title, editorUndo.redoMenuItemTitle)
        XCTAssertEqual(hosted.window.firstResponder?.tryToPerform(Selector(("redo:")), with: nil), true)
        XCTAssertEqual(session.text, "# Title\n\nHelloab\n")
        XCTAssertTrue(hosted.window.firstResponder === controller.webView)
    }

    /// An edit typed in the editor is undone from the focused preview too: both panes' edits
    /// are steps of one stack (gate PT5, "from either pane").
    func testAnEditTypedInTheEditorIsUndoneFromTheFocusedPreview() async throws {
        let hosted = try await makePreviewTextEditHost()
        let (controller, session) = (hosted.controller, hosted.session)
        let source = session.text
        let insertion = (source as NSString).range(of: "Hello").upperBound
        controller.setTextEditingEnabled(true)

        XCTAssertTrue(hosted.window.makeFirstResponder(hosted.editor))
        let editor = try XCTUnwrap(hosted.editor as? NSTextInputClient)
        editor.insertText("!", replacementRange: NSRange(location: insertion, length: 0))
        try await waitUntil("the editor's edit reaches the session") {
            session.text == "# Title\n\nHello!\n"
        }

        XCTAssertTrue(hosted.window.makeFirstResponder(controller.webView))
        XCTAssertEqual(hosted.window.firstResponder?.tryToPerform(Selector(("undo:")), with: nil), true)
        try await waitUntil("the undo reaches the session") { session.text == source }
        XCTAssertTrue(hosted.window.firstResponder === controller.webView)
    }

    func testEditablePreviewCannotConsumeUndoAfterWriterHandoff() async throws {
        let hosted = try await makePreviewTextEditHost()
        hosted.controller.setTextEditingEnabled(true)
        let host = try await focusPreview(in: hosted.window)
        let editor = try XCTUnwrap(hosted.editor as? NSTextInputClient)
        editor.insertText("!", replacementRange: NSRange(location: 0, length: 0))
        let item = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        XCTAssertTrue(host.validateUserInterfaceItem(item))
        let source = hosted.session.text
        let other = hosted.appState.makeSiblingFacade(admitsFileOperations: true)
        other.setCurrentDocument(hosted.session, requestingEditorFocus: false)
        defer { other.setCurrentDocument(DocumentSession(), requestingEditorFocus: false) }
        XCTAssertNil(hosted.appState.previewUndoWriter(for: hosted.session))
        XCTAssertFalse(host.validateUserInterfaceItem(item))
        host.undo(nil)
        XCTAssertEqual(hosted.session.text, source)
        XCTAssertTrue(hosted.editor.undoManager?.canUndo == true)
    }

    /// The range must hold what the preview expects, and an edit planned on one document
    /// does not reach the next one shown.
    func testPreviewTextEditsAreRefusedForAnotherRangeOrDocument() async throws {
        let hosted = try await makePreviewTextEditHost()
        let (controller, session) = (hosted.controller, hosted.session)
        controller.setTextEditingEnabled(true)
        let source = session.text
        let hello = (source as NSString).range(of: "Hello")

        let first = try await settledRender(of: controller, session: session)
        controller.receive(.textEdited(TextEditedPayload(
            renderID: first.renderID, version: first.version, sequence: 1,
            offset: hello.location, length: hello.length, replacement: "Howdy", expected: "World"
        )))
        XCTAssertEqual(session.text, source, "The range does not hold the expected text")

        // The refusal ended that chain; one from the render that followed is applied.
        let second = try await settledRender(of: controller, session: session)
        XCTAssertGreaterThan(second.renderID, first.renderID)
        controller.receive(.textEdited(TextEditedPayload(
            renderID: second.renderID, version: second.version, sequence: 1,
            offset: hello.location, length: hello.length, replacement: "Howdy", expected: "Hello"
        )))
        XCTAssertEqual(session.text, "# Title\n\nHowdy\n")
        try await waitForPreviewToShow("Howdy", in: controller)

        let stale = try await settledRender(of: controller, session: session)
        hosted.appState.openWorkspaceFile(hosted.root.appendingPathComponent("b.md").standardizedFileURL)
        try await waitForPreviewToShow("Other", in: controller)
        controller.receive(.textEdited(TextEditedPayload(
            renderID: stale.renderID, version: stale.version, sequence: 1,
            offset: 0, length: 0, replacement: "!", expected: ""
        )))
        XCTAssertEqual(hosted.appState.shownSession.text, "Other\n")
        XCTAssertEqual(session.text, "# Title\n\nHowdy\n")
    }

    private struct PreviewTextEditHost {
        let appState: AppState
        let root: URL
        let controller: PreviewController
        let window: NSWindow
        let editor: NSView
        let session: DocumentSession
    }

    /// `a.md` shown in a production window with its preview rendered.
    private func makePreviewTextEditHost() async throws -> PreviewTextEditHost {
        let fixture = try makeWorkspaceFixture(files: [
            "a.md": "# Title\n\nHello\n",
            "b.md": "Other\n",
        ])
        let appState = fixture.appState
        appState.setLayoutMode(.sourcePreview)
        appState.openExternalFile(fixture.root)
        try await waitUntil("workspace opens a.md with an installed capture") {
            appState.shownSession.fileURL?.lastPathComponent == "a.md"
                && appState.workspaceInstalledCaptureGeneration == appState.workspaceGeneration
        }
        let group = makeHostedWorkspaceGroup(fixture: fixture)
        let mounted = mountDesignatedKeyWorkspace(in: group, appState: appState)
        designateKeyWindow(mounted, in: group)
        let controller = try XCTUnwrap(group.members.first?.host.previewLifecycle.controllerForShutdown)
        try await waitForPreviewToShow("Hello", in: controller)
        let window = try XCTUnwrap(controller.hostWindow)
        let editor = try XCTUnwrap(EditorReplaceCommandDispatcher.installedEditor(in: window))
        return PreviewTextEditHost(
            appState: appState,
            root: fixture.root,
            controller: controller,
            window: window,
            editor: editor,
            session: appState.shownSession
        )
    }

    private func waitForPreviewToShow(_ text: String, in controller: PreviewController) async throws {
        try await waitUntil("preview shows \(text)", timeout: 8) {
            // The page may not have loaded yet.
            let body = try await controller.webView.evaluateJavaScriptReply(
                "document.getElementById('preview-root')?.textContent ?? ''"
            ) as? String
            return body?.contains(text) == true
        }
    }

    /// The newest render of `session`, once the observer's debounce has passed and the
    /// render has completed.
    private func settledRender(
        of controller: PreviewController,
        session: DocumentSession
    ) async throws -> (renderID: Int, version: Int) {
        try await Task.sleep(nanoseconds: 450_000_000)
        try await waitUntil("newest render completes") {
            controller.scrollDeliveryState.completedRenderID != nil
                && controller.scrollDeliveryState.completedRenderID == controller.previewProvenanceForTesting.renderID
                && controller.previewProvenanceForTesting.version == session.version
        }
        return try (XCTUnwrap(controller.previewProvenanceForTesting.renderID), session.version)
    }
}
