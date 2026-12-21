import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
import PreviewKit
import WebKit
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    private struct PreviewUndoWorkspace {
        let app: AppState
        let group: HostedWorkspaceGroup
        let window: DesignatedKeyWindow
    }

    private func mountPreviewUndoWorkspace(source: String) async throws -> PreviewUndoWorkspace {
        let fixture = try makeWorkspaceFixture(files: ["post.md": source])
        let app = fixture.appState
        app.setLayoutMode(.sourcePreview)
        app.openExternalFile(fixture.root)
        try await waitUntil("source opens") { app.shownSession.text == source }
        let group = makeHostedWorkspaceGroup(fixture: fixture)
        let window = mountDesignatedKeyWorkspace(in: group, appState: app)
        designateKeyWindow(window, in: group)
        return PreviewUndoWorkspace(app: app, group: group, window: window)
    }

    /// Start at WebKit's actual first responder, which may be a child of the WKWebView.
    private func focusPreview(in window: NSWindow) async throws -> PreviewWebHostView {
        let webView = try await waitForView(WKWebView.self, in: window)
        XCTAssertTrue(window.makeFirstResponder(webView))
        var responder = window.firstResponder
        while let current = responder, current !== window, !(current is PreviewWebHostView) {
            responder = current.nextResponder
        }
        return try XCTUnwrap(responder as? PreviewWebHostView)
    }

    func testPreviewUndoStopsAtWriterSynchronizationBeforeTheNextViewUpdate() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "old text")
        let app = workspace.app
        let window = workspace.window
        let host = try await focusPreview(in: window)
        let focus = try XCTUnwrap(window.firstResponder)
        let editor = try XCTUnwrap(editorTextView(in: window))
        let history = try XCTUnwrap(editor.undoManager)
        let undo = Selector(("undo:"))
        let item = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        editor.insertText("X", replacementRange: NSRange(location: 2, length: 1))
        XCTAssertTrue(app.shownSession.isDirty)
        XCTAssertTrue(history.canUndo)

        // No yield here. The next keystroke sees the stale buffer and must synchronize it.
        let replacement = "🧪新"
        app.replaceDocumentText(replacement)
        XCTAssertEqual(editor.text, "olX text")
        editor.insertText("?", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.text, replacement)
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: item))
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)

        editor.insertText("!", replacementRange: NSRange(location: replacement.utf16.count, length: 0))
        XCTAssertEqual(app.shownSession.text, replacement + "!")
        let target = try XCTUnwrap(host.supplementalTarget(forAction: undo, sender: item) as? NSResponder)
        XCTAssertTrue(target === editor)
        XCTAssertTrue(NSApp.sendAction(undo, to: target, from: item))
        XCTAssertFalse(editor.validateMenuItem(item))
        XCTAssertTrue(NSApp.sendAction(undo, to: target, from: item))
        XCTAssertEqual(editor.text, replacement)
        XCTAssertEqual(app.shownSession.text, replacement)
        XCTAssertTrue(history.canRedo)
        XCTAssertTrue(window.firstResponder === focus)
    }

    func testPreviewCannotConsumeHistoryAfterRejectedTypingAtTheSameRevision() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "abc")
        let app = workspace.app
        let window = workspace.window
        let host = try await focusPreview(in: window)
        let editor = try XCTUnwrap(editorTextView(in: window))
        let history = try XCTUnwrap(editor.undoManager)
        let session = app.shownSession
        let identity = ObjectIdentifier(session)
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        let revision = session.version
        let writer = try XCTUnwrap(app.editorWriterInstallations[identity])
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: editor))
        let undo = Selector(("undo:"))
        XCTAssertTrue(host.supplementalTarget(forAction: undo, sender: nil) as? NSResponder === editor)

        // Revoke the writer after preflight, before the native edit publishes.
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                if editor.text == "ABc" {
                    app.editorWriterInstallations[identity] = nil
                }
            }
        }
        editor.insertText("B", replacementRange: NSRange(location: 1, length: 1))
        NotificationCenter.default.removeObserver(observer)
        XCTAssertNil(app.editorWriterInstallations[identity])
        XCTAssertEqual(session.version, revision)
        XCTAssertEqual(editor.text, "Abc")
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))

        // Restoring authority alone cannot make the refused edit a Preview target.
        let coordinator = try XCTUnwrap(editor.textDelegate as? MarkdownTextViewCoordinator)
        XCTAssertTrue(coordinator.preflightTextMutation(in: editor))
        XCTAssertEqual(app.editorWriterInstallations[identity], writer)
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
        history.undo()
        XCTAssertEqual(session.text, "abc")
        XCTAssertFalse(history.canUndo)
    }

    func testPreviewUndoWaitsForWriterAfterIdenticalReload() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "local")
        let app = workspace.app
        let window = workspace.window
        let editor = try XCTUnwrap(editorTextView(in: window))
        let session = app.shownSession
        let file = try XCTUnwrap(session.fileURL)
        let identity = ObjectIdentifier(session)
        app.workspaceWatcher?.stop()
        editor.insertText("L", replacementRange: NSRange(location: 0, length: 1))
        let revision = session.version
        let writer = try XCTUnwrap(app.editorWriterInstallations[identity])
        try "conflict".write(to: file, atomically: true, encoding: .utf8)
        app.refreshWorkspaceAfterFileSystemChange()
        try await waitUntil("disk conflict is ready for Reload") {
            app.externalChangePrompt != nil && app.externalDiskInspectionTasks.isEmpty
        }
        try session.text.write(to: file, atomically: true, encoding: .utf8)
        let host = try await focusPreview(in: window)
        let undo = Selector(("undo:"))
        XCTAssertTrue(host.supplementalTarget(forAction: undo, sender: nil) as? NSResponder === editor)
        app.reloadExternallyChangedFile()
        XCTAssertTrue(app.isExternalSourceMutationFenced(for: session))
        XCTAssertEqual(app.editorWriterInstallations[identity], writer)
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
        try await waitUntil("identical Reload completes") {
            !app.isExternalSourceMutationFenced(for: session) && app.externalChangePrompt == nil
        }

        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(session.version, revision)
        XCTAssertEqual(session.text, "Local")
        XCTAssertNil(app.editorWriterInstallations[identity])
        XCTAssertTrue(app.liveEditorDocumentBindingInstallations(for: session).contains(writer))
        let reloadedHost = try await focusPreview(in: window)
        XCTAssertTrue(reloadedHost === host)
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
        XCTAssertNil(app.editorWriterInstallations[identity], "Menu validation must not acquire a writer")
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        XCTAssertFalse(editor.undoManager?.canRedo == true)

        editor.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        XCTAssertEqual(app.editorWriterInstallations[identity], writer)
        let target = try XCTUnwrap(host.supplementalTarget(forAction: undo, sender: nil) as? NSResponder)
        XCTAssertTrue(target.tryToPerform(undo, with: nil))
        XCTAssertEqual(session.text, "Local")
    }

    func testPreviewCannotUndoOrRedoAfterAnotherWindowAdoptsTheWriter() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "abc")
        let app = workspace.app
        let window = workspace.window
        let host = try await focusPreview(in: window)
        let editor = try XCTUnwrap(editorTextView(in: window))
        let history = try XCTUnwrap(editor.undoManager)
        let session = app.shownSession
        let identity = ObjectIdentifier(session)
        let undo = Selector(("undo:"))
        let redo = Selector(("redo:"))
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        editor.insertText("B", replacementRange: NSRange(location: 1, length: 1))
        history.undo()
        let original = try XCTUnwrap(app.editorWriterInstallations[identity])
        XCTAssertTrue(host.supplementalTarget(forAction: redo, sender: nil) as? NSResponder === editor)
        let other = app.makeSiblingFacade(admitsFileOperations: true)
        other.setCurrentDocument(session, requestingEditorFocus: false)
        XCTAssertTrue(app.supersededEditorWriterInstallations.contains(original))
        XCTAssertNil(app.editorWriterInstallations[identity])
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
        XCTAssertNil(host.supplementalTarget(forAction: redo, sender: nil))

        let binding = other.editorDocumentBinding(for: session)
        let adopted = EditorDocumentBindingInstallation(
            bindingID: binding.id, installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(adopted))
        XCTAssertEqual(other.previewUndoWriter(for: session), adopted)
        XCTAssertNil(app.previewUndoWriter(for: session))
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
        XCTAssertNil(host.supplementalTarget(forAction: redo, sender: nil))
        XCTAssertEqual(app.editorWriterInstallations[identity], adopted)
        XCTAssertTrue(history.canUndo)
        XCTAssertTrue(history.canRedo)
        XCTAssertEqual(session.text, "Abc")

        other.setCurrentDocument(DocumentSession(), requestingEditorFocus: false)
        binding.onLifecycle(.revoked(adopted))
        XCTAssertEqual(app.editorWriterInstallations[identity], original)
        let target = try XCTUnwrap(host.supplementalTarget(forAction: redo, sender: nil) as? NSResponder)
        XCTAssertTrue(target.tryToPerform(redo, with: nil))
        XCTAssertEqual(session.text, "ABc")
    }

    func testPreviewWaitsForANativeEditAfterSaveAsAndRename() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "abc")
        let app = workspace.app
        let window = workspace.window
        let editor = try XCTUnwrap(editorTextView(in: window))
        let session = app.shownSession
        let original = try XCTUnwrap(session.fileURL)
        let copy = original.deletingLastPathComponent().appendingPathComponent("copy.md")
        let undo = Selector(("undo:"))
        try await waitUntil("workspace tree is installed") {
            app.workspaceInstalledCaptureGeneration == app.workspaceGeneration
        }
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        try app.saveCurrentDocumentAs(to: copy)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "abc")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "Abc")
        for filename in ["copy.md", "renamed.md"] {
            if filename == "renamed.md" {
                try await waitUntil("Save As destination is ready for Rename") {
                    app.workspaceInstalledCaptureGeneration == app.workspaceGeneration
                        && app.workspaceTree?.root.children.contains { $0.relativePath == "copy.md" } == true
                }
                let node = try XCTUnwrap(app.workspaceTree?.root.children.first { $0.relativePath == "copy.md" })
                app.renameWorkspaceItem(id: node.id, to: filename)
            }
            try await waitUntil("editor installs the new document identity") {
                session.fileURL?.lastPathComponent == filename
                    && self.editorIdentity(in: window) == app.activeEditorDocumentIdentity
            }
            let host = try await focusPreview(in: window)
            XCTAssertTrue(app.shownSession === session)
            XCTAssertEqual(session.text, "Abc")
            XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
            editor.insertText("!", replacementRange: NSRange(location: 3, length: 0))
            let target = try XCTUnwrap(host.supplementalTarget(forAction: undo, sender: nil) as? NSResponder)
            XCTAssertTrue(target.tryToPerform(undo, with: nil))
            XCTAssertEqual(session.text, "Abc")
            XCTAssertEqual(editor.text, "Abc")
        }
    }

    func testPreviewLeavesMarkedTextAndHistoryAloneUntilCommit() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "a")
        let app = workspace.app
        let window = workspace.window
        let host = try await focusPreview(in: window)
        let editor = try XCTUnwrap(editorTextView(in: window))
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        let undo = Selector(("undo:"))
        XCTAssertTrue(host.supplementalTarget(forAction: undo, sender: nil) as? NSResponder === editor)
        editor.textSelection = NSRange(location: 1, length: 0)
        editor.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: nil))
        XCTAssertNil(host.supplementalTarget(forAction: Selector(("redo:")), sender: nil))
        XCTAssertEqual(editor.text, "Aㄓ")
        XCTAssertEqual(app.shownSession.text, "A")
        XCTAssertTrue(editor.undoManager?.canUndo == true)
        editor.insertText("中", replacementRange: .notFound)
        XCTAssertEqual(app.shownSession.text, "A中")
        let target = try XCTUnwrap(host.supplementalTarget(forAction: undo, sender: nil) as? NSResponder)
        XCTAssertTrue(target.tryToPerform(undo, with: nil))
        XCTAssertEqual(app.shownSession.text, "A")
    }

    func testPreviewUndoStopsAtTheSourceReconciledDuringComposition() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "aoldB")
        let app = workspace.app
        let window = workspace.window
        let editor = try XCTUnwrap(editorTextView(in: window))
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertTrue(editor.undoManager?.canUndo == true)

        // Another writer replaces "old" while the local composition is pending.
        editor.textSelection = NSRange(location: 4, length: 0)
        editor.setMarkedText("ㄊ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        XCTAssertTrue(editor.hasMarkedText())
        app.replaceDocumentText("A🧪B")
        editor.insertText("臺", replacementRange: .notFound)
        let reconciled = "A🧪臺B"
        XCTAssertEqual(app.shownSession.text, reconciled)
        XCTAssertEqual(editor.text, reconciled)
        let host = try await focusPreview(in: window)
        let focus = try XCTUnwrap(window.firstResponder)
        let undo = Selector(("undo:"))
        let item = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        XCTAssertNil(host.supplementalTarget(forAction: undo, sender: item))

        editor.insertText("!", replacementRange: NSRange(location: reconciled.utf16.count, length: 0))
        XCTAssertEqual(app.shownSession.text, reconciled + "!")
        let target = try XCTUnwrap(host.supplementalTarget(forAction: undo, sender: item) as? NSResponder)
        XCTAssertTrue(target.tryToPerform(undo, with: item))
        XCTAssertEqual(app.shownSession.text, reconciled)
        XCTAssertEqual(editor.text, reconciled)
        XCTAssertFalse(editor.validateMenuItem(item))
        XCTAssertTrue(window.firstResponder === focus)
        let redo = Selector(("redo:"))
        let redoItem = NSMenuItem(title: "Redo", action: redo, keyEquivalent: "Z")
        let redoTarget = try XCTUnwrap(host.supplementalTarget(forAction: redo, sender: redoItem) as? NSResponder)
        XCTAssertTrue(redoTarget.tryToPerform(redo, with: redoItem))
        XCTAssertEqual(app.shownSession.text, reconciled + "!")
        XCTAssertEqual(editor.text, reconciled + "!")
        XCTAssertTrue(window.firstResponder === focus)
    }

    func testPreviewRoutesNativeTaskUndoAndRedoWithoutMovingFocus() async throws {
        let source = "- [ ] task\n"
        let workspace = try await mountPreviewUndoWorkspace(source: source)
        let app = workspace.app
        let window = workspace.window
        let host = try await focusPreview(in: window)
        let editor = try XCTUnwrap(editorTextView(in: window))
        let undo = Selector(("undo:"))
        let redo = Selector(("redo:"))
        let undoItem = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: redo, keyEquivalent: "Z")
        func target(_ action: Selector) -> NSResponder? {
            host.supplementalTarget(forAction: action, sender: nil) as? NSResponder
        }

        // Exercise routing independently of how the native step was registered.
        let focus = try XCTUnwrap(window.firstResponder)
        XCTAssertNil(target(undo))
        editor.insertText("x", replacementRange: NSRange(location: 3, length: 1))
        let checked = "- [x] task\n"
        XCTAssertEqual(app.shownSession.text, checked)
        XCTAssertTrue(window.firstResponder === focus)
        XCTAssertNil(host.supplementalTarget(forAction: Selector(("toggleBoldface:")), sender: nil))
        XCTAssertTrue(target(undo) === editor)
        XCTAssertTrue(editor.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, editor.undoManager?.undoMenuItemTitle)
        XCTAssertFalse(editor.validateMenuItem(redoItem))
        XCTAssertTrue(try XCTUnwrap(target(undo)).tryToPerform(undo, with: undoItem))
        XCTAssertEqual(app.shownSession.text, source)
        XCTAssertTrue(window.firstResponder === focus)
        XCTAssertFalse(editor.validateMenuItem(undoItem))
        XCTAssertTrue(editor.validateMenuItem(redoItem))
        XCTAssertTrue(try XCTUnwrap(target(redo)).tryToPerform(redo, with: redoItem))
        XCTAssertEqual(app.shownSession.text, checked)
        XCTAssertTrue(window.firstResponder === focus)

        designateKeyWindow(nil, in: workspace.group)
        XCTAssertNil(target(undo))
        designateKeyWindow(window, in: workspace.group)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertNil(target(undo))
        let refocusedHost = try await focusPreview(in: window)
        XCTAssertTrue(refocusedHost === host)
        XCTAssertTrue(target(undo) === editor)
        editor.isEditable = false
        XCTAssertNil(target(undo))
        editor.isEditable = true
    }

    func testPreviewStopsRoutingAsSoonAsWholeSourceChanges() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "abc")
        let app = workspace.app
        let host = try await focusPreview(in: workspace.window)
        let editor = try XCTUnwrap(editorTextView(in: workspace.window))
        let undo = Selector(("undo:"))
        let undoItem = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        func target() -> NSResponder? {
            host.supplementalTarget(forAction: undo, sender: undoItem) as? NSResponder
        }
        editor.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertTrue(target() === editor)
        app.replaceDocumentText("different source")
        XCTAssertNil(target(), "The installed source is already stale")
        try await waitUntil("whole source replacement installs") { editor.text == "different source" }
        XCTAssertNil(target(), "Do not expose an older native step for a non-native write")
        editor.insertText("D", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertEqual(app.shownSession.text, "Different source")
        XCTAssertTrue(try XCTUnwrap(target()).tryToPerform(undo, with: undoItem))
        XCTAssertEqual(app.shownSession.text, "different source")
        XCTAssertFalse(editor.validateMenuItem(undoItem), "A second undo must not reach the old source")
    }
}
