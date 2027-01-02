import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// A folder's rows, its shown document and its registration survive files that cannot be read,
/// hidden files, links, and a first scan that fails.
@MainActor
final class WorkspaceReloadRowsAppTests: SharedRootAppTestCase {
    // MARK: - Unreadable files

    func testFolderOpensWhenItsFirstFileCannotBeRead() async throws {
        let root = try makeRoot("root", files: ["b.md": "beta text"])
        try writeInvalidUTF8(to: root.appendingPathComponent("a.md"))

        try await assertFolderOpensWithoutItsFirstFile(root)
    }

    /// The link's name makes a Markdown row, but its target cannot be opened as Markdown.
    func testFolderOpensWhenItsFirstRowLinksToAFileWithoutAMarkdownName() async throws {
        let root = try makeRoot("root", files: ["LICENSE": "license text", "b.md": "beta text"])
        try link("a.md", to: "LICENSE", in: root)

        try await assertFolderOpensWithoutItsFirstFile(root)
    }

    private func assertFolderOpensWithoutItsFirstFile(_ root: URL) async throws {
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        await primary.workspaceReloadTask?.value
        primary.workspaceWatcher?.stop()

        XCTAssertNotNil(node("a.md", in: primary))
        XCTAssertNotNil(node("b.md", in: primary))
        XCTAssertEqual(primary.workspaceInstalledCaptureGeneration, primary.workspaceGeneration)
        XCTAssertNil(primary.workspaceTree?.selectedNodeID)
        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")
        primary.openWorkspaceFile(root.appendingPathComponent("b.md"))
        XCTAssertEqual(primary.shownSession.text, "beta text")
    }

    func testRefreshInstallsWhenTheShownFileCannotBeRead() async throws {
        let root = try makeRoot("root")
        try await open(primary, root: root)
        XCTAssertEqual(selectedPath, "a.md")
        try writeInvalidUTF8(to: root.appendingPathComponent("a.md"))

        try await assertRefreshKeepsTheShownFile(root)
    }

    func testRefreshInstallsWhenALinkToAFileWithoutAMarkdownNameReplacedTheShownFile() async throws {
        let root = try makeRoot("root", files: ["LICENSE": "license text", "a.md": "alpha text"])
        try await open(primary, root: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("a.md"))
        try link("a.md", to: "LICENSE", in: root)

        try await assertRefreshKeepsTheShownFile(root)
    }

    private func assertRefreshKeepsTheShownFile(_ root: URL) async throws {
        try Data("new".utf8).write(to: root.appendingPathComponent("c.md"))

        await refresh()

        XCTAssertNotNil(node("c.md", in: primary))
        XCTAssertEqual(primary.workspaceInstalledCaptureGeneration, primary.workspaceGeneration)
        XCTAssertEqual(selectedPath, "a.md")
        XCTAssertEqual(primary.shownSession.text, "alpha text")
        XCTAssertNil(primary.presentedError, "a refresh does not repeat the file's error")
    }

    func testRefreshInstallsWhenAFolderReplacedTheShownFile() async throws {
        let root = try makeRoot("root")
        try await open(primary, root: root)
        let shown = primary.shownSession
        let shownURL = root.appendingPathComponent("a.md")
        try FileManager.default.removeItem(at: shownURL)
        try FileManager.default.createDirectory(at: shownURL, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: root.appendingPathComponent("c.md"))

        await refresh()

        XCTAssertNotNil(node("c.md", in: primary))
        XCTAssertEqual(primary.workspaceInstalledCaptureGeneration, primary.workspaceGeneration)
        XCTAssertTrue(primary.shownSession === shown)
        XCTAssertNil(selectedPath)
        XCTAssertNil(primary.presentedError)
    }

    // MARK: - Hidden files

    func testRefreshKeepsAShownHiddenFile() async throws {
        let root = try makeRoot("root", files: ["a.md": "alpha text", ".draft.md": "draft text"])
        try await open(primary, root: root)
        primary.openWorkspaceFile(root.appendingPathComponent(".draft.md"))
        XCTAssertEqual(primary.shownSession.text, "draft text")

        await refresh()
        XCTAssertEqual(primary.shownSession.text, "draft text")

        // With every file shown, the scan has no row for a hidden file, even for a shown one.
        primary.toggleShowAllFiles()
        await primary.workspaceReloadTask?.value
        XCTAssertNil(node(".draft.md", in: primary))
        XCTAssertEqual(primary.shownSession.text, "draft text")
        XCTAssertNil(selectedPath)
        XCTAssertNil(primary.presentedError)
    }

    // MARK: - Links

    func testLinkedRowOpensItsTargetInsideTheFolder() async throws {
        let root = try makeRoot("root", files: ["a.md": "alpha text", "target.md": "target text"])
        try link("alias.md", to: "target.md", in: root)
        try await open(primary, root: root)
        let alias = try XCTUnwrap(node("alias.md", in: primary)?.id)
        let first = try XCTUnwrap(node("a.md", in: primary)?.id)

        XCTAssertTrue(primary.selectWorkspaceNode(id: alias))
        XCTAssertEqual(primary.shownSession.text, "target text")
        XCTAssertEqual(primary.shownSession.fileURL?.lastPathComponent, "target.md")
        XCTAssertEqual(selectedPath, "target.md")

        // The Files list reads in the background and commits afterwards.
        XCTAssertTrue(primary.selectWorkspaceNode(id: first))
        let read = try await primary.prepareWorkspaceNodeSelection(id: alias)
        XCTAssertTrue(try primary.commitWorkspaceNodeSelection(XCTUnwrap(read), requestingEditorFocus: false))
        XCTAssertEqual(primary.shownSession.fileURL?.lastPathComponent, "target.md")
        XCTAssertNil(primary.presentedError)
    }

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

    // MARK: - Registration

    /// Two windows with their own state for one folder could overwrite each other's files.
    func testASecondWindowSharesAFolderWhoseFirstScanFailed() async throws {
        let root = try makeRoot("root")
        try await openWithFailedScan(root)

        try await open(second, root: root)

        XCTAssertTrue(second.workspaceRootContext === primary.workspaceRootContext)
        XCTAssertEqual(primary.workspaceTree?.root.children.count, 2, "the new scan serves both windows")
        XCTAssertEqual(second.workspaceTree?.root.children.count, 2)
        try primary.closeWorkspaceForReplacement()
        XCTAssertTrue(primary.registry.activeWorkspaceRoots.first === second.workspaceRootContext)
    }

    func testOpeningAFolderAgainAfterItsFirstScanFailedScansItAgain() async throws {
        let root = try makeRoot("root")
        try await openWithFailedScan(root)

        try await open(primary, root: root)

        XCTAssertEqual(primary.workspaceTree?.root.children.count, 2)
        XCTAssertEqual(scanner.count(root), 2)
        XCTAssertEqual(primary.shownSession.text, "alpha text")
    }

    func testAFailedRetryIsReportedInTheWindowThatAskedForIt() async throws {
        let root = try makeRoot("root")
        try await openWithFailedScan(root)

        scanner.failNextScan()
        try second.openWorkspace(url: root, rememberAsLastOpened: false)
        await second.workspaceReloadTask?.value

        XCTAssertEqual(second.presentedError?.title, "Could Not Open Workspace")
        XCTAssertNil(primary.presentedError)
    }

    func testAFailedRetryIsReportedInTheOtherWindowOnceTheAskingWindowLeft() async throws {
        let root = try makeRoot("root")
        try await openWithFailedScan(root)

        scanner.failNextScan()
        await scanner.gate.holdNext()
        try second.openWorkspace(url: root, rememberAsLastOpened: false)
        let retry = try XCTUnwrap(second.workspaceReloadTask)
        try second.closeWorkspaceForReplacement()
        await scanner.gate.release()
        await retry.value

        XCTAssertEqual(primary.presentedError?.title, "Could Not Open Workspace")
        XCTAssertNil(second.presentedError)
    }

    // MARK: - Hard links

    func testSearchResultWithASecondNameInTheFolderSaysWhyItStaysClosed() async throws {
        let root = try makeRoot("root", files: ["a.md": "alpha text", "b.md": "needle"])
        try FileManager.default.linkItem(
            at: root.appendingPathComponent("b.md"), to: root.appendingPathComponent("c.md")
        )
        try await open(primary, root: root)
        let shown = primary.shownSession

        try await activateSearchResult("b.md", query: "needle")

        XCTAssertEqual(primary.presentedError?.title, "Could Not Open Search Result")
        XCTAssertTrue(primary.presentedError?.message.contains("c.md") == true)
        XCTAssertTrue(primary.shownSession === shown)
        XCTAssertEqual(selectedPath, "a.md")
    }

    func testSearchResultOpenUnderAnotherNameElsewhereSaysWhyItStaysClosed() async throws {
        let root = try makeRoot("root", files: ["a.md": "alpha text", "b.md": "needle"])
        let outside = directory.appendingPathComponent("outside.md")
        try FileManager.default.linkItem(at: root.appendingPathComponent("b.md"), to: outside)
        try second.open(url: outside, rememberAsLastOpened: false, preserveWorkspace: false)
        try await open(primary, root: root)
        let shown = primary.shownSession

        try await activateSearchResult("b.md", query: "needle")

        XCTAssertEqual(primary.presentedError?.title, "Could Not Open Search Result")
        XCTAssertTrue(primary.shownSession === shown)
        XCTAssertEqual(second.shownSession.text, "needle")
    }

    // MARK: - Support

    private var selectedPath: String? {
        primary.workspaceTree?.selectedNode?.relativePath
    }

    private func refresh() async {
        primary.refreshWorkspaceAfterFileSystemChange()
        await primary.workspaceReloadTask?.value
    }

    private func openWithFailedScan(_ root: URL) async throws {
        scanner.failNextScan()
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        await primary.workspaceReloadTask?.value
        primary.workspaceWatcher?.stop()
        XCTAssertEqual(primary.presentedError?.title, "Could Not Open Workspace")
        primary.presentedError = nil
    }

    private func activateSearchResult(_ path: String, query: String) async throws {
        primary.setWorkspaceSearchQuery(TextSearchQuery(pattern: query))
        try await waitUntil("the search result arrives") {
            self.primary.workspaceSearchState.fileResults.contains { $0.relativePath == path }
        }
        let state = primary.workspaceSearchState
        let result = try XCTUnwrap(state.fileResults.first { $0.relativePath == path })
        XCTAssertFalse(try primary.activateWorkspaceSearchResult(
            context: XCTUnwrap(state.activeContext), fileResult: result, match: XCTUnwrap(result.matches.first)
        ))
    }

    private func link(_ name: String, to destination: String, in root: URL) throws {
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent(name).path, withDestinationPath: destination
        )
    }

    private func writeInvalidUTF8(to url: URL) throws {
        try Data([0xFF, 0xFE, 0x41]).write(to: url)
    }
}
