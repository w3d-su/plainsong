import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// Opening the parent folder or a subfolder of the open one while the shown document lies in
/// both. The document keeps its session and text, and moves to the new folder's authority.
@MainActor
final class WorkspaceOverlappingFolderOpenAppTests: SharedRootAppTestCase {
    private static let files = [
        "a-first.md": "first",
        "inner/a-first.md": "inner first",
        "inner/draft.md": "on disk",
    ]

    func testOpeningTheParentFolderKeepsTheShownDocumentAndItsUnsavedText() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        installEditor(for: draft)
        edit(draft, "unsaved")

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()

        XCTAssertNotNil(node("a-first.md", in: primary))
        XCTAssertNotNil(node("inner/a-first.md", in: primary))
        try assertShown(draft, text: "unsaved", at: "inner/draft.md")
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "on disk")

        try primary.save(session: draft)
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "unsaved")
        XCTAssertFalse(draft.isDirty)
    }

    func testOpeningASubfolderKeepsTheShownDocumentAndItsUnsavedText() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: outer)
        let draft = try showDocument("inner/draft.md")
        installEditor(for: draft)
        edit(draft, "unsaved")

        try primary.openWorkspace(url: inner, rememberAsLastOpened: false)
        try await finishOpening()

        XCTAssertNotNil(node("a-first.md", in: primary))
        XCTAssertNil(node("inner/a-first.md", in: primary))
        try assertShown(draft, text: "unsaved", at: "draft.md")
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "on disk")

        try primary.save(session: draft)
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "unsaved")
        XCTAssertFalse(draft.isDirty)
    }

    /// With no editor installed the close saves the document instead of retiring it.
    func testOpeningTheParentFolderWithoutAnEditorSavesAndKeepsTheShownDocument() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        edit(draft, "typed")

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()

        XCTAssertNotNil(node("a-first.md", in: primary))
        try assertShown(draft, text: "typed", at: "inner/draft.md", isDirty: false)
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "typed")
    }

    /// A file opened by URL holds its proof another way than one picked in the sidebar.
    func testOpeningTheParentFolderKeepsADocumentOpenedByURL() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        try primary.open(
            url: inner.appendingPathComponent("draft.md"), rememberAsLastOpened: false, preserveWorkspace: true
        )
        let draft = primary.shownSession
        XCTAssertEqual(draft.text, "on disk")
        installEditor(for: draft)
        edit(draft, "unsaved")

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()

        try assertShown(draft, text: "unsaved", at: "inner/draft.md")
        try primary.save(session: draft)
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "unsaved")
    }

    func testGoingUpAndBackDownKeepsTheDocumentAndStillSavesItOnClose() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        let (binding, installation) = installEditor(for: draft)
        edit(draft, "unsaved")

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()
        edit(draft, "unsaved twice")
        try primary.openWorkspace(url: inner, rememberAsLastOpened: false)
        try await finishOpening()
        try assertShown(draft, text: "unsaved twice", at: "draft.md")

        primary.closeWorkspace()
        XCTAssertNil(primary.presentedError)
        binding.onLifecycle(.revoked(installation))
        XCTAssertEqual(try text(at: inner.appendingPathComponent("draft.md")), "unsaved twice")
        XCTAssertTrue(primary.retiredEditorDocumentSessions.isEmpty)
    }

    /// An undecided Reload / Keep Mine stays undecided, and Keep Mine still works afterwards.
    func testOpeningTheParentFolderKeepsAnUnresolvedExternalChange() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        let draftURL = inner.appendingPathComponent("draft.md")
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        installEditor(for: draft)
        edit(draft, "mine")
        try Data("theirs".utf8).write(to: draftURL)
        primary.handleExternalChange(for: draft)
        try await waitUntil("the conflict shows") { self.primary.externalChangePrompt != nil }

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()

        try assertShown(draft, text: "mine", at: "inner/draft.md")
        XCTAssertNotNil(primary.externalChangePrompt)
        XCTAssertEqual(try text(at: draftURL), "theirs")

        primary.keepMineForExternallyChangedFile()
        try await finishKeepMine(of: draft, at: draftURL)
    }

    /// Keep Mine reads the file at the location it started with. The move must not turn that
    /// into a missing file.
    func testOpeningTheParentFolderWhileKeepMineReadsStillKeepsMine() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        let draftURL = inner.appendingPathComponent("draft.md")
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        installEditor(for: draft)
        edit(draft, "mine")
        try Data("theirs".utf8).write(to: draftURL)
        primary.handleExternalChange(for: draft)
        try await waitUntil("the conflict shows") { self.primary.externalChangePrompt != nil }
        primary.workspaceReloadPostPrepareHook = { [weak primary] in
            guard let primary else { return }
            primary.workspaceReloadPostPrepareHook = nil
            primary.keepMineForExternallyChangedFile()
        }

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()
        try await finishKeepMine(of: draft, at: draftURL)
    }

    /// Typing while the new folder is being read makes the reload start over.
    func testTypingWhileTheParentFolderOpensIsKept() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        installEditor(for: draft)
        edit(draft, "unsaved")
        primary.workspaceReloadPostPrepareHook = { [weak primary] in
            guard let primary else { return }
            primary.workspaceReloadPostPrepareHook = nil
            primary.replaceDocumentText("unsaved and more", in: draft)
            primary.cancelAutosave(for: draft)
        }

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()

        XCTAssertEqual(scanner.count(outer), 2)
        try assertShown(draft, text: "unsaved and more", at: "inner/draft.md")
    }

    /// The file is gone before the app heard about it. The text in the editor is the only copy.
    func testOpeningTheParentFolderAfterTheFileWasDeletedKeepsTheText() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        installEditor(for: draft)
        edit(draft, "unsaved")
        try FileManager.default.removeItem(at: inner.appendingPathComponent("draft.md"))

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        try await finishOpening()

        XCTAssertNotNil(node("a-first.md", in: primary))
        XCTAssertTrue(primary.shownSession === draft)
        XCTAssertEqual(draft.text, "unsaved")
        XCTAssertNotNil(primary.missingFilePrompt)
    }

    func testARefusedMovePutsTheDocumentsProofBack() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        edit(draft, "typed")
        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        primary.workspaceReloadTask?.cancel()
        let binding = try XCTUnwrap(primary.anchoredSessionFileBinding(for: draft))
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: outer)
        let read = try await primary.prepareAnchoredWorkspaceReloadFile(
            rootAuthority: authority, candidateURL: authority.location(relativePath: "inner/draft.md").fileURL
        )

        XCTAssertThrowsError(try primary.prepareMovedShownDocumentActivation(PreparedWorkspaceReloadFile(
            location: read.location,
            file: MarkdownFile(url: outer, text: read.file.text, fileKind: read.file.fileKind),
            metadata: read.metadata,
            sha256Digest: read.sha256Digest,
            preparedImageAssetAuthority: read.preparedImageAssetAuthority
        ), provenLocation: read.location))

        XCTAssertEqual(primary.anchoredSessionFileBinding(for: draft), binding)
        XCTAssertFalse(primary.registry.isWarmSession(draft))
    }

    /// The folder on disk at the document's path is a different one, so the text must not
    /// move to it, and nothing may write there.
    func testOpeningTheParentFolderRefusesAReplacedFolderAtTheDocumentsPath() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        let inner = outer.appendingPathComponent("inner", isDirectory: true)
        let draftURL = inner.appendingPathComponent("draft.md")
        try await open(primary, root: inner)
        let draft = try showDocument("draft.md")
        installEditor(for: draft)
        edit(draft, "unsaved")
        let binding = try XCTUnwrap(primary.anchoredSessionFileBinding(for: draft))
        try FileManager.default.moveItem(at: inner, to: outer.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("another file".utf8).write(to: draftURL)

        try primary.openWorkspace(url: outer, rememberAsLastOpened: false)
        await primary.workspaceReloadTask?.value
        primary.workspaceWatcher?.stop()

        XCTAssertNotNil(primary.presentedError)
        XCTAssertTrue(primary.shownSession === draft)
        XCTAssertEqual(draft.text, "unsaved")
        XCTAssertEqual(primary.anchoredSessionFileBinding(for: draft), binding)
        XCTAssertThrowsError(try primary.save(session: draft))
        XCTAssertEqual(try text(at: draftURL), "another file")
    }

    func testAFolderThatCannotOpenKeepsTheOldWorkspace() async throws {
        let outer = try makeRoot("outer", files: Self.files)
        try await open(primary, root: outer)
        let draft = try showDocument("inner/draft.md")
        installEditor(for: draft)
        edit(draft, "unsaved")
        let tree = primary.workspaceTree

        XCTAssertThrowsError(try primary.openWorkspace(
            url: outer.appendingPathComponent("gone", isDirectory: true), rememberAsLastOpened: false
        ))

        XCTAssertEqual(primary.workspaceRootURL, outer)
        XCTAssertEqual(primary.workspaceTree, tree)
        XCTAssertTrue(primary.shownSession === draft)
        XCTAssertEqual(draft.text, "unsaved")
        XCTAssertTrue(draft.isDirty)
    }

    private func showDocument(_ path: String) throws -> DocumentSession {
        XCTAssertTrue(try primary.selectWorkspaceNode(id: XCTUnwrap(node(path, in: primary)).id))
        XCTAssertEqual(primary.shownSession.text, "on disk")
        XCTAssertNotNil(primary.editorImageAssetInserter)
        return primary.shownSession
    }

    @discardableResult
    private func installEditor(
        for session: DocumentSession
    ) -> (AppEditorDocumentBinding, EditorDocumentBindingInstallation) {
        let binding = primary.editorDocumentBinding(for: session)
        let installation = EditorDocumentBindingInstallation(
            bindingID: binding.id, installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(installation))
        primary.registerEditorDocumentSourceSynchronizer(
            { _ in true }, installation: installation, session: session, expectedBindingID: binding.id
        )
        return (binding, installation)
    }

    private func finishKeepMine(of draft: DocumentSession, at url: URL) async throws {
        try await waitUntil("Keep Mine finishes") { self.primary.externalChangePrompt == nil }
        primary.cancelAutosave(for: draft)
        try assertShown(draft, text: "mine", at: "inner/draft.md")
        try primary.save(session: draft)
        XCTAssertEqual(try text(at: url), "mine")
    }

    private func edit(_ session: DocumentSession, _ text: String) {
        primary.replaceDocumentText(text, in: session)
        primary.cancelAutosave(for: session)
        XCTAssertTrue(session.isDirty)
    }

    private func finishOpening() async throws {
        await primary.workspaceReloadTask?.value
        primary.workspaceWatcher?.stop()
        XCTAssertNil(primary.presentedError)
        XCTAssertEqual(primary.workspaceInstalledCaptureGeneration, primary.workspaceGeneration)
        XCTAssertFalse(try XCTUnwrap(primary.workspaceTree).root.children.isEmpty, "the sidebar is empty")
    }

    private func assertShown(
        _ session: DocumentSession, text: String, at path: String, isDirty: Bool = true,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertTrue(primary.shownSession === session, "another document is shown", file: file, line: line)
        XCTAssertEqual(session.text, text, file: file, line: line)
        XCTAssertEqual(session.isDirty, isDirty, file: file, line: line)
        XCTAssertEqual(primary.workspaceTree?.selectedNode?.relativePath, path, file: file, line: line)
        let location = try XCTUnwrap(primary.anchoredSessionFileBinding(for: session)?.location, file: file, line: line)
        XCTAssertEqual(location.rootAuthority, primary.workspaceSearchRootAuthority, file: file, line: line)
        XCTAssertEqual(location.relativePath, path, file: file, line: line)
        XCTAssertNil(primary.missingFilePrompt, file: file, line: line)
        if primary.externalChangePrompt == nil {
            XCTAssertNotNil(primary.editorImageAssetInserter, "images can no longer be pasted", file: file, line: line)
        }
    }

    private func text(at url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }
}
