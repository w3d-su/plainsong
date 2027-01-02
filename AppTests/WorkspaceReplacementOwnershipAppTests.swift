import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

@MainActor
final class WorkspaceReplacementOwnershipAppTests: SharedRootAppTestCase {
    func testReopeningRetriesFailedRetirementAndAllowsSavingAndSwitchingAgain() async throws {
        let (file, original, owner) = try await failTeardownSave()
        let next = try XCTUnwrap(primary.shownSession.fileURL)

        try openAlone(file)

        let reopened = primary.shownSession
        XCTAssertNil(primary.workspaceRootURL)
        XCTAssertTrue(reopened !== original)
        XCTAssertEqual(reopened.text, "local A")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local A")
        XCTAssertFalse(original.isDirty)
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertNil(primary.retainedManagedSessionLocation(for: original))
        XCTAssertTrue(owner.hasStopped)

        let release = installEditor()
        primary.replaceDocumentText("saved again", in: reopened)
        try primary.saveCurrentDocument()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "saved again")
        try openAlone(next)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === reopened)
        release()
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertEqual(primary.shownSession.text, "B")
        XCTAssertNil(primary.presentedError)
    }

    func testReopeningFinishesRetirementWhenAutosaveAlreadyRetried() async throws {
        let (file, original, owner) = try await failTeardownSave()
        primary.flushAutosaveIfNeeded()
        XCTAssertFalse(original.isDirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local A")

        try openAlone(file)

        XCTAssertTrue(owner.hasStopped)
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertEqual(primary.shownSession.text, "local A")
        primary.replaceDocumentText("after flush")
        try primary.saveCurrentDocument()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "after flush")
    }

    func testReopeningUnderAnotherSpellingFinishesTheRetirement() async throws {
        let (file, owner) = try await leaveSavedRetirement("sub/caf\u{E9}.md")
        try assertOpening(otherSpelling(of: file), finishesTheRetirementOf: file, owner)
    }

    func testReopeningThroughAHardLinkFinishesTheRetirement() async throws {
        let (file, owner) = try await leaveSavedRetirement("sub/post.md")
        try assertOpening(hardLink(to: file), finishesTheRetirementOf: file, owner)
    }

    /// Saving the unsaved text replaces the file, and the other spelling then reaches the new one.
    func testUnsavedFileUnderAnotherSpellingWaitsForRevocation() async throws {
        let (file, original, release) = try await leaveUnsavedFile("sub/caf\u{E9}.md")
        let root = primary.workspaceRootURL
        let other = try otherSpelling(of: file)

        XCTAssertThrowsError(try openAlone(other))

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local A")
        release()
        try openAlone(other)
        XCTAssertEqual(primary.shownSession.text, "local A")
        try assertShownTextSaves(to: other)
    }

    /// Saving the unsaved text replaces the file, but the link keeps the old one, which then has
    /// no other owner.
    func testHardLinkOfAnUnsavedFileOpensBesideThePreviousEditor() async throws {
        let (file, original, release) = try await leaveUnsavedFile("sub/post.md")
        let link = try hardLink(to: file)

        try openAlone(link)

        XCTAssertEqual(primary.shownSession.text, "A")
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        try assertShownTextSaves(to: link)
        release()
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local A")
    }

    func testHardLinkWaitsForAnotherWindowsPreviousEditor() async throws {
        let file = try await openFolder("A", file: "sub/post.md", in: second)
        let original = second.shownSession
        let release = installEditor(in: second)
        _ = try await openFolder("B", file: "next.md", in: second)
        _ = try await openFolder("C", file: "other.md")
        let shown = primary.shownSession
        let root = primary.workspaceRootURL
        let link = try hardLink(to: file)

        XCTAssertThrowsError(try openAlone(link))

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertTrue(primary.shownSession === shown)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        release()
        try openAlone(link)
        XCTAssertEqual(primary.shownSession.text, "A")
        try assertShownTextSaves(to: link)
    }

    func testNestedFileStillHeldByPreviousEditorWaitsForRevocation() async throws {
        let file = try await openFolder("A", file: "sub/post.md")
        let original = primary.shownSession
        let release = installEditor()
        _ = try await openFolder("B", file: "next.md")
        let next = primary.shownSession
        let root = primary.workspaceRootURL

        XCTAssertThrowsError(try openAlone(file))

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertTrue(primary.shownSession === next)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        release()
        try openAlone(file)
        XCTAssertNil(primary.workspaceRootURL)
        XCTAssertEqual(primary.shownSession.text, "A")
    }

    func testSecondSwitchWaitsForPreviousEditorAtSamePath() async throws {
        let file = try await openFolder("A", file: "sub/post.md")
        let original = primary.shownSession
        let releaseOriginal = installEditor()
        try openAlone(file)
        let reopened = primary.shownSession
        XCTAssertTrue(reopened !== original)
        let releaseReopened = installEditor()
        let next = try makeRoot("B", files: ["next.md": "B"]).appendingPathComponent("next.md")

        XCTAssertThrowsError(try openAlone(next)) { error in
            guard case let AppStateError.duplicateSessionOwnership(url) = error else {
                return XCTFail("Expected a duplicate owner, got \(error)")
            }
            XCTAssertEqual(url, file)
        }
        XCTAssertTrue(primary.shownSession === reopened)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        XCTAssertTrue(primary.registry.warmSession(at: file) === reopened)

        releaseOriginal()
        try openAlone(next)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === reopened)
        releaseReopened()
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertEqual(primary.shownSession.text, "B")
    }

    func testUnconfirmedCleanWriteAfterRevocationKeepsBothDocumentsAndCurrentFolder() async throws {
        let file = try await openFolder("A", file: "sub/post.md")
        let original = primary.shownSession
        let release = installEditor()
        let write = WorkspaceIndeterminateFileWrite(
            reason: .durabilityFailed, preparedMetadata: nil, recoveryArtifact: .none
        )
        primary.anchoredFileSaveOverride = { _, _, _ in .committedButIndeterminate(write) }
        XCTAssertThrowsError(try primary.saveCurrentDocument())
        primary.anchoredFileSaveOverride = nil
        XCTAssertFalse(original.isDirty)
        let version = try XCTUnwrap(primary.pendingExternalFileVersions[file])
        let identity = ObjectIdentifier(original)
        let context = try XCTUnwrap(primary.indeterminateSessionWriteContexts[identity])
        let nextFile = try await openFolder("B", file: "next.md")
        release()
        let retirement = try XCTUnwrap(primary.retiredEditorDocumentSessions[file])
        XCTAssertTrue(retirement.awaitingInstallations.isEmpty)
        let owner = try XCTUnwrap(retirement.securityScopedAuthorityOwners.first)
        let next = primary.shownSession
        let root = primary.workspaceRootURL
        let generation = primary.workspaceGeneration
        primary.replaceDocumentText("local B", in: next)
        primary.cancelAutosave(for: next)

        assertUnresolvedChange(file)

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertEqual(primary.workspaceGeneration, generation)
        XCTAssertEqual(primary.workspaceTree?.selectedNode?.relativePath, "next.md")
        XCTAssertTrue(primary.shownSession === next)
        XCTAssertTrue(next.isDirty)
        XCTAssertEqual(next.text, "local B")
        XCTAssertEqual(try String(contentsOf: nextFile, encoding: .utf8), "B")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "A")
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        XCTAssertEqual(original.text, "A")
        XCTAssertFalse(original.isDirty)
        XCTAssertFalse(owner.hasStopped)
        XCTAssertEqual(primary.pendingExternalFileVersions[file], version)
        XCTAssertEqual(primary.pendingExternalTexts[file], "A")
        XCTAssertEqual(primary.indeterminateSessionWrites[identity], write)
        XCTAssertEqual(primary.indeterminateSessionWriteContexts[identity], context)
    }

    func testUnconfirmedWriteWithoutAPendingVersionBlocksReplacementBeforeRetirement() async throws {
        let file = try await openFolder("A", file: "sub/post.md")
        let original = primary.shownSession
        let root = primary.workspaceRootURL
        let release = installEditor()
        defer { release() }
        let identity = ObjectIdentifier(original)
        let location = try XCTUnwrap(primary.retainedManagedSessionLocation(for: original))
        // The file was unreadable during reconciliation but is accessible again at Open.
        primary.indeterminateSessionWrites[identity] = WorkspaceIndeterminateFileWrite(
            reason: .durabilityFailed, preparedMetadata: nil, recoveryArtifact: .none
        )
        primary.indeterminateSessionWriteContexts[identity] = IndeterminateSessionWriteContext(
            location: location, preparedSHA256Digest: AppState.contentHash(original.text)
        )
        XCTAssertNil(primary.pendingExternalFileVersions[file])
        XCTAssertNil(primary.pendingExternalTexts[file])

        XCTAssertThrowsError(try openAlone(file))

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertTrue(primary.shownSession === original)
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertNotNil(primary.indeterminateSessionWrites[identity])
        XCTAssertNil(primary.pendingExternalFileVersions[file])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "A")
    }

    func testShownConflictWithoutAnEditorKeepsTheWorkspace() async throws {
        let file = try await openFolder("A", file: "sub/post.md")
        let original = primary.shownSession
        let root = primary.workspaceRootURL
        try Data("outside".utf8).write(to: file)
        primary.pendingExternalTexts[file] = "outside"

        assertUnresolvedChange(file)

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertTrue(primary.shownSession === original)
        XCTAssertEqual(original.text, "A")
        XCTAssertEqual(primary.pendingExternalTexts[file], "outside")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "outside")
    }

    /// Autosave saves the text after the failed teardown save, so the old session is clean but its
    /// retirement remains.
    private func leaveSavedRetirement(_ path: String) async throws -> (URL, RetiredWorkspaceAuthorityOwner) {
        let (file, original, owner) = try await failTeardownSave(path)
        primary.flushAutosaveIfNeeded()
        XCTAssertFalse(original.isDirty)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        return (file, owner)
    }

    private func assertOpening(
        _ other: URL,
        finishesTheRetirementOf file: URL,
        _ owner: RetiredWorkspaceAuthorityOwner
    ) throws {
        try openAlone(other)

        XCTAssertNil(primary.workspaceRootURL)
        XCTAssertNil(primary.retiredEditorDocumentSessions[file])
        XCTAssertTrue(owner.hasStopped)
        XCTAssertEqual(primary.shownSession.text, "local A")
        try assertShownTextSaves(to: other)
    }

    private func assertShownTextSaves(to file: URL) throws {
        primary.replaceDocumentText("saved again")
        try primary.saveCurrentDocument()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "saved again")
        XCTAssertNil(primary.presentedError)
    }

    /// The same path with the accented letter of its name composed instead of decomposed, or the
    /// other way around.
    private func otherSpelling(of file: URL) throws -> URL {
        let folder = try WorkspaceFileSystemRootAuthority(rootURL: file.deletingLastPathComponent())
        let spellings = try ["caf\u{E9}.md", "cafe\u{301}.md"].map { try folder.location(relativePath: $0).fileURL }
        return try XCTUnwrap(spellings.first { !primary.exactFileURLSpellingMatches($0, file) })
    }

    private func hardLink(to file: URL) throws -> URL {
        let link = directory.appendingPathComponent("linked.md")
        try FileManager.default.linkItem(at: file, to: link)
        return link
    }

    /// Edits a file of one folder, then opens another folder while the first editor is still live.
    private func leaveUnsavedFile(_ path: String) async throws -> (URL, DocumentSession, () -> Void) {
        let file = try await openFolder("A", file: path)
        let original = primary.shownSession
        let release = installEditor()
        primary.replaceDocumentText("local A", in: original)
        primary.cancelAutosave(for: original)
        _ = try await openFolder("B", file: "next.md")
        return (file, original, release)
    }

    private func failTeardownSave(
        _ path: String = "sub/post.md"
    ) async throws -> (URL, DocumentSession, RetiredWorkspaceAuthorityOwner) {
        let (file, original, release) = try await leaveUnsavedFile(path)
        let root = primary.workspaceRootURL
        let next = primary.shownSession
        primary.anchoredFileSaveOverride = { _, _, _ in throw CocoaError(.fileWriteUnknown) }
        defer { primary.anchoredFileSaveOverride = nil }
        release()
        XCTAssertEqual(primary.presentedError?.title, "Could Not Save Retired File")
        primary.presentedError = nil
        let retirement = try XCTUnwrap(primary.retiredEditorDocumentSessions[file])
        let owner = try XCTUnwrap(retirement.securityScopedAuthorityOwners.first)
        XCTAssertTrue(retirement.awaitingInstallations.isEmpty)

        // A failed retry must still leave the original text available for the next attempt.
        XCTAssertThrowsError(try openAlone(file))
        XCTAssertTrue(primary.shownSession === next)
        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertTrue(primary.retiredEditorDocumentSessions[file]?.session === original)
        XCTAssertFalse(owner.hasStopped)
        XCTAssertTrue(original.isDirty)
        XCTAssertEqual(original.text, "local A")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "A")
        return (file, original, owner)
    }

    private func assertUnresolvedChange(_ file: URL) {
        XCTAssertThrowsError(try openAlone(file)) { error in
            guard case let AppStateError.unresolvedExternalChange(url) = error else {
                return XCTFail("Expected an unresolved external change, got \(error)")
            }
            XCTAssertEqual(url, file)
        }
    }

    private func openFolder(_ name: String, file: String, in window: AppState? = nil) async throws -> URL {
        let window = window ?? primary!
        let root = try makeRoot(name, files: [file: name])
        WorkspaceFixtureEventSettle.settle(root: root)
        try await open(window, root: root)
        XCTAssertEqual(window.shownSession.text, name)
        return try XCTUnwrap(window.sessionStateURL(for: window.shownSession))
    }

    private func openAlone(_ file: URL) throws {
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
    }

    private func installEditor(in window: AppState? = nil) -> () -> Void {
        let window = window ?? primary!
        let binding = window.editorDocumentBinding(for: window.shownSession)
        let installation = EditorDocumentBindingInstallation(
            bindingID: binding.id, installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(installation))
        return { binding.onLifecycle(.revoked(installation)) }
    }
}
