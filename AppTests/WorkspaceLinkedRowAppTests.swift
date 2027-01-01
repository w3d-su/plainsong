import Foundation
@testable import Plainsong
import XCTest

/// Rows of the file tree that are symbolic links.
@MainActor
final class WorkspaceLinkedRowAppTests: SharedRootAppTestCase {
    func testLinkedRowLeavingTheFolderIsStillRefused() async throws {
        let root = try makeRoot("root")
        try Data("outside text".utf8).write(to: directory.appendingPathComponent("outside.md"))
        try link("z.md", to: "../outside.md", in: root)
        try await open(primary, root: root)
        let row = try XCTUnwrap(node("z.md", in: primary)?.id)

        XCTAssertFalse(primary.selectWorkspaceNode(id: row))

        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")
        XCTAssertEqual(primary.shownSession.text, "alpha text")
        XCTAssertEqual(selectedPath, "a.md")
    }

    func testLinkedRowIsSelectedForTheHiddenDocumentItPointsTo() async throws {
        let root = try makeRoot("root", files: ["a.md": "alpha text", ".github/README.md": "readme text"])
        try link("README.md", to: ".github/README.md", in: root)
        try await open(primary, root: root)

        primary.openWorkspaceFile(root.appendingPathComponent(".github/README.md"))
        XCTAssertEqual(primary.shownSession.text, "readme text")
        XCTAssertEqual(selectedPath, "README.md")

        primary.toggleShowAllFiles()
        await primary.workspaceReloadTask?.value
        XCTAssertNil(node(".github/README.md", in: primary))
        XCTAssertEqual(primary.shownSession.text, "readme text")
        XCTAssertEqual(selectedPath, "README.md")
        XCTAssertNil(primary.presentedError)
    }

    private var selectedPath: String? {
        primary.workspaceTree?.selectedNode?.relativePath
    }

    private func link(_ name: String, to destination: String, in root: URL) throws {
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent(name).path, withDestinationPath: destination
        )
    }
}
