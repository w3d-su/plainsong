import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

/// Images dropped on the mounted editor go through the inserter that `DocumentEditor` last handed it,
/// which works only for the file it was made for.
@MainActor
extension EditorFindHostedGateTests {
    /// As if the file could not be opened again right after a save: the editor refuses images until
    /// the folder is read. The end of that read does not update the window, so it has to update
    /// the editor.
    func testHostedEditorAcceptsImagesAgainAfterTheFolderIsRead() async throws {
        let hosted = try await makeHostedEditorWorkspace(source: "alpha\n")
        let appState = hosted.appState
        appState.workspaceWatcher?.stop()
        await appState.workspaceReloadTask?.value
        await appState.completionWorkspaceTask?.value
        try await waitForHostedReplaceObservationQuiescence(hosted)
        let editor = try hostedEditor(hosted)
        let picture = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString).png")
        try reconciledFixturePNG().write(to: picture)
        defer { try? FileManager.default.removeItem(at: picture) }

        let identity = ObjectIdentifier(appState.shownSession)
        let replaced = try XCTUnwrap(appState.editorImageAssetDocumentAuthorities[identity])
        appState.save()
        XCTAssertNil(appState.presentedError)
        appState.editorImageAssetDocumentAuthorities[identity] = replaced
        appState.objectWillChange.send()
        try await waitUntil("the editor refuses images") { editor.imageFileDropHandler == nil }

        appState.scheduleWorkspaceReload(
            root: hosted.fixture.root,
            selectFirstIfNeeded: false,
            errorTitle: "Reload"
        )
        await appState.workspaceReloadTask?.value
        XCTAssertNil(appState.presentedError)
        try await waitUntil("the editor accepts images again") { editor.imageFileDropHandler != nil }
        XCTAssertEqual(editor.imageFileDropHandler?(editor, [picture]), true)
        try await waitUntil("the image link is inserted") { appState.shownSession.text.contains("![") }
    }
}
