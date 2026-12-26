import AppKit
@testable import EditorKit
@testable import MarkdownCore
@testable import Plainsong
import XCTest

/// Images dropped on the mounted editor go through the inserter that `DocumentEditor` last handed it.
/// Stop the watcher to isolate the immediate update from the save. A later folder read can
/// republish the session if image authority changes, as covered by `ImageDropAfterFolderReadHostedTests`.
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

    private func makeQuietHostedWorkspace() async throws -> HostedReplaceWorkspace {
        let hosted = try await makeHostedEditorWorkspace(source: "alpha\n")
        hosted.appState.workspaceWatcher?.stop()
        await hosted.appState.completionWorkspaceTask?.value
        return hosted
    }
}
