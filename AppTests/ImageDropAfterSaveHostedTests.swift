import AppKit
@testable import EditorKit
@testable import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// Images dropped on the mounted editor go through the inserter that `DocumentEditor` last handed it.
/// Reading the folder again would hand it a new one too, only later, so the watcher is stopped here.
@MainActor
extension EditorFindHostedGateTests {
    /// A save replaces the file, and an inserter works only for the file it was made for. Saving an
    /// unchanged document alters nothing the editor shows, so the save itself has to announce it.
    func testHostedImageDropRightAfterSavingAnUnchangedDocument() async throws {
        let hosted = try await makeQuietHostedWorkspace()
        let editor = try hostedEditor(hosted)
        let picture = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString).png")
        try reconciledFixturePNG().write(to: picture)
        defer { try? FileManager.default.removeItem(at: picture) }
        XCTAssertFalse(hosted.appState.shownSession.isDirty)

        hosted.appState.save()
        XCTAssertNil(hosted.appState.presentedError)
        try await Task.sleep(nanoseconds: 100_000_000) // One view update.
        XCTAssertEqual(editor.imageFileDropHandler?(editor, [picture]), true)

        try await waitUntil("the image link is inserted") {
            hosted.appState.shownSession.text.contains("![")
        }
    }

    /// Moving an item to the Trash can take a while, and no image is inserted until it ends. The
    /// editor has to refuse one meanwhile, not accept it and drop it.
    func testHostedEditorRefusesImagesWhileAWorkspaceItemIsBeingTrashed() async throws {
        let hosted = try await makeQuietHostedWorkspace()
        let editor = try hostedEditor(hosted)
        XCTAssertNotNil(editor.imageFileDropHandler)
        let sessions: [DocumentSession] = []

        try hosted.appState.beginWorkspaceNamespaceMutation(sessions)
        try await waitUntil("the editor refuses images") { editor.imageFileDropHandler == nil }
        hosted.appState.endWorkspaceNamespaceMutation(sessions)
        try await waitUntil("the editor accepts images again") { editor.imageFileDropHandler != nil }
    }

    /// Moving an unopened item to the Trash in one root also fences drops in the other.
    func testHostedImageDropTracksNamespaceMutationsInAnotherRoot() async throws {
        let hosted = try await makeQuietHostedWorkspace()
        let editor = try hostedEditor(hosted)
        let other = hosted.appState.makeSiblingFacade(admitsFileOperations: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let png = try reconciledFixturePNG()
        try png.write(to: root.appendingPathComponent("drop.png"))
        settleFixtureFileSystemEvents(at: root)
        try other.openWorkspace(url: root, rememberAsLastOpened: false)
        defer { other.closeWorkspace() }
        await other.workspaceReloadTask?.value
        other.workspaceWatcher?.stop()
        let authority = try XCTUnwrap(other.workspaceSearchRootAuthority)
        XCTAssertFalse(other.workspaceRootContext === hosted.appState.workspaceRootContext)
        // The image importer refuses symlinks in any component of the source path.
        let picture = authority.canonicalRootURL.appendingPathComponent("drop.png")
        let destination = hosted.fixture.root.appendingPathComponent("assets/drop.png")

        let originalDrop = try XCTUnwrap(editor.imageFileDropHandler)
        let originalInserter = try XCTUnwrap(hosted.appState.editorImageAssetInserter)
        let sessions: [DocumentSession] = []
        do {
            try other.beginWorkspaceNamespaceMutation(sessions)
            defer { other.endWorkspaceNamespaceMutation(sessions) }
            try await waitUntil("the other root disables drops") { editor.imageFileDropHandler == nil }
            XCTAssertFalse(originalDrop(editor, [picture]))
            // An already captured inserter must still refuse placement at the asynchronous boundary.
            let refused = await originalInserter([.file(picture)])
            XCTAssertTrue(refused.relativePaths.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            await refused.discard()
            XCTAssertEqual(hosted.appState.shownSession.text, "alpha\n")
        }

        // No reload, edit or focus change in the receiving window should be needed.
        try await waitUntil("the other root re-enables drops") { editor.imageFileDropHandler != nil }
        XCTAssertEqual(editor.imageFileDropHandler?(editor, [picture]), true)
        try await waitUntil("the restored handler commits the image link") {
            hosted.appState.shownSession.text.contains("![](assets/drop.png)")
                && hosted.appState.workspaceImageAssetInsertionCount == 0
        }
        XCTAssertEqual(try Data(contentsOf: destination), png)
        XCTAssertEqual(editor.text, hosted.appState.shownSession.text)
        XCTAssertNil(hosted.appState.presentedError)
    }

    private func makeQuietHostedWorkspace() async throws -> HostedReplaceWorkspace {
        let hosted = try await makeHostedEditorWorkspace(source: "alpha\n")
        hosted.appState.workspaceWatcher?.stop()
        await hosted.appState.completionWorkspaceTask?.value
        return hosted
    }
}
