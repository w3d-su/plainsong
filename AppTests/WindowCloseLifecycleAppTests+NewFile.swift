import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// New File beside a workspace document that still holds an unresolved change: after its window
/// closed, and while its window shows another document.
extension WindowCloseLifecycleAppTests {
    func testNewFileRefusesAnotherLetterCaseOfAConflictTheLastRootCloseRetired() async throws {
        let root = try makeRoot("blog")
        let file = root.appendingPathComponent("a.md")
        try XCTSkipIf(
            WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: WorkspaceFileSystemLocation(fileURL: file)),
            "this volume keeps names that differ only by case apart"
        )
        try await open(primary, root: root)
        let session = try await showConflict(at: file, in: primary)
        install(session, in: primary)
        firstWindow.performClose(nil)
        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertTrue(second.isEmptyWorkspaceWindow)

        second.createNewFile(at: root.appendingPathComponent("A.md"))

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "theirs")
        XCTAssertEqual(session.text, "alpha mine")
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(second.isEmptyWorkspaceWindow)
        XCTAssertEqual(second.presentedError?.title, "Could Not Create File")
    }

    /// The chosen URL has the file's own bytes. The check decomposed them and the folder scan
    /// does not, so even the very same file missed its owner.
    func testNewFileRefusesAnAccentedFileAnOpenWorkspaceStillHoldsUnsaved() async throws {
        let names = ["\u{E9}.md", "\u{304C}.md"]
        let root = try makeRoot("blog")
        let files = try names.map { try createFile(named: $0, in: root, text: "alpha") }
        try await open(primary, root: root)
        for file in files {
            let session = try await showConflict(at: file, in: primary)
            primary.openWorkspaceFile(root.appendingPathComponent("b.md"))
            try await waitUntil("window 1 shows b.md") {
                self.primary.shownSession.fileURL?.lastPathComponent == "b.md"
            }
            XCTAssertTrue(primary.registry.isWarmSession(session))

            second.dismissError()
            second.createNewFile(at: file)

            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "theirs", file.lastPathComponent)
            XCTAssertEqual(session.text, "alpha mine")
            XCTAssertTrue(session.isDirty)
            XCTAssertTrue(second.isEmptyWorkspaceWindow)
            XCTAssertEqual(second.presentedError?.title, "Could Not Create File")
        }
    }

    /// Shows `file` in `facade` with unsaved text over a change another program made on disk.
    private func showConflict(at file: URL, in facade: AppState) async throws -> DocumentSession {
        facade.openWorkspaceFile(file)
        try await waitUntil("the window shows \(file.lastPathComponent)") {
            facade.shownSession.fileURL?.lastPathComponent == file.lastPathComponent
        }
        let session = facade.shownSession
        facade.replaceDocumentText("alpha mine", in: session)
        let stateURL = try XCTUnwrap(facade.sessionStateURL(for: session))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("theirs".utf8))
        try handle.close()
        facade.pendingExternalTexts[stateURL] = "theirs"
        facade.externalChangePrompt = AppState.ExternalChangePrompt(fileURL: stateURL)
        return session
    }
}
