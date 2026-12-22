import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

/// Renaming the open file and reloading identical bytes both release the writer. Source
/// keeps its text and history, so Undo, Redo and Paste must still work there.
@MainActor
extension EditorFindHostedGateTests {
    func testSourceUndoRedoAndPasteWorkAfterRename() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "one two")
        let app = workspace.app
        let session = app.shownSession
        try await waitUntil("workspace tree is installed") {
            app.workspaceInstalledCaptureGeneration == app.workspaceGeneration
        }
        try await assertSourceHistorySurvivesWriterRelease(in: workspace) { round in
            let current = try XCTUnwrap(session.fileURL?.lastPathComponent)
            let renamed = "renamed-\(round).md"
            try await self.waitUntil("the tree lists the open file") {
                app.workspaceInstalledCaptureGeneration == app.workspaceGeneration
                    && app.workspaceTree?.root.children.contains { $0.relativePath == current } == true
            }
            let node = try XCTUnwrap(app.workspaceTree?.root.children.first { $0.relativePath == current })
            app.renameWorkspaceItem(id: node.id, to: renamed)
            try await self.waitUntil("editor installs the renamed identity") {
                session.fileURL?.lastPathComponent == renamed
                    && self.editorIdentity(in: workspace.window) == app.activeEditorDocumentIdentity
            }
        }
    }

    func testSourceUndoRedoAndPasteWorkAfterIdenticalReload() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "one two")
        let app = workspace.app
        let session = app.shownSession
        let file = try XCTUnwrap(session.fileURL)
        app.workspaceWatcher?.stop()
        try await assertSourceHistorySurvivesWriterRelease(in: workspace) { round in
            try "conflict \(round)".write(to: file, atomically: true, encoding: .utf8)
            app.refreshWorkspaceAfterFileSystemChange()
            try await self.waitUntil("disk conflict is ready for Reload") {
                app.externalChangePrompt != nil && app.externalDiskInspectionTasks.isEmpty
            }
            try session.text.write(to: file, atomically: true, encoding: .utf8)
            app.reloadExternallyChangedFile()
            try await self.waitUntil("identical Reload completes") {
                !app.isExternalSourceMutationFenced(for: session) && app.externalChangePrompt == nil
            }
        }
    }

    /// Rename commits these two steps together. The shortcut can arrive before SwiftUI
    /// gives the editor the new revision, so nothing here yields to the main run loop.
    func testSourceUndoAndRedoWorkBeforeTheEditorSeesTheRename() async throws {
        let workspace = try await mountPreviewUndoWorkspace(source: "one two")
        let app = workspace.app
        let session = app.shownSession
        let file = try XCTUnwrap(session.fileURL)
        let editor = try XCTUnwrap(editorTextView(in: workspace.window))
        let coordinator = try XCTUnwrap(editor.textDelegate as? MarkdownTextViewCoordinator)
        let history = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(workspace.window.makeFirstResponder(editor))
        editor.insertText("O", replacementRange: NSRange(location: 0, length: 1))
        editor.insertText("T", replacementRange: NSRange(location: 4, length: 1))

        let steps = [("undo:", "One two"), ("undo:", "one two"), ("redo:", "One two"), ("redo:", "One Two")]
        for (round, step) in steps.enumerated() {
            app.editorWriterInstallations[ObjectIdentifier(session)] = nil
            session.relocate(to: file.deletingLastPathComponent().appendingPathComponent("renamed-\(round).md"))
            XCTAssertFalse(coordinator.canProveCurrentInstalledSource(), "The editor must still be behind")
            XCTAssertTrue(NSApp.sendAction(Selector((step.0)), to: editor, from: nil))
            XCTAssertEqual(session.text, step.1)
            XCTAssertEqual(editor.text, step.1)
        }
        session.relocate(to: file)
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)
    }

    private func assertSourceHistorySurvivesWriterRelease(
        in workspace: PreviewUndoWorkspace,
        release: (Int) async throws -> Void
    ) async throws {
        let app = workspace.app
        // An autosave between the tree scan and a rename would make its node stale.
        app.preferences.setAutosaveIntervalSeconds(30)
        let session = app.shownSession
        let identity = ObjectIdentifier(session)
        let editor = try XCTUnwrap(editorTextView(in: workspace.window))
        let history = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(workspace.window.makeFirstResponder(editor))
        editor.insertText("O", replacementRange: NSRange(location: 0, length: 1))
        editor.insertText("T", replacementRange: NSRange(location: 4, length: 1))

        let steps: [(edit: () throws -> Void, expected: String)] = [
            ({ XCTAssertTrue(NSApp.sendAction(Selector(("undo:")), to: editor, from: nil)) }, "One two"),
            ({ XCTAssertTrue(NSApp.sendAction(Selector(("redo:")), to: editor, from: nil)) }, "One Two"),
            ({ try self.pasteText(" 🧪三", at: 7, into: editor) }, "One Two 🧪三"),
        ]
        for (round, step) in steps.enumerated() {
            try await release(round)
            XCTAssertNil(app.editorWriterInstallations[identity], "round \(round) must release the writer")
            XCTAssertTrue(editorTextView(in: workspace.window) === editor)
            try step.edit()
            XCTAssertEqual(session.text, step.expected)
            XCTAssertEqual(editor.text, step.expected)
            XCTAssertNotNil(app.editorWriterInstallations[identity])
        }

        for expected in ["One Two", "One two", "one two"] {
            history.undo()
            XCTAssertEqual(session.text, expected)
        }
        XCTAssertFalse(history.canUndo)
    }

    private func pasteText(_ string: String, at location: Int, into editor: MarkdownSTTextView) throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(string, forType: .string))
        editor.textSelection = NSRange(location: location, length: 0)
        XCTAssertTrue(editor.readSelection(from: pasteboard, type: .string))
    }
}
