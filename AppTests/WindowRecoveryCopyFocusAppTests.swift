import AppKit
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// WD1 for recovery copies and for paths that are not a user request
/// (`docs/window-state-gates.md` §4.1, W4 bullet 1). Recovery Show/Keep Editor Copy brings
/// forward the window that shows the copy. Recovery promotion, trash completion, and a
/// background reload leave the document in its window and move no focus.
@MainActor
final class WindowRecoveryCopyFocusAppTests: SharedRootAppTestCase {
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        try await super.setUp()
        KeyWindowRouter.shared.resetFocusForTesting()
        KeyWindowRouter.shared.attach(makeWindow(), to: primary)
        KeyWindowRouter.shared.attach(makeWindow(), to: second)
    }

    override func tearDown() async throws {
        for window in windows {
            window.orderOut(nil)
        }
        windows = []
        try await super.tearDown()
    }

    func testRecoveryShowEditorCopyFocusesTheWindowShowingTheCopy() async throws {
        try await assertTextRecoveryAction(.showEditorCopy)
    }

    func testRecoveryKeepEditorCopyFocusesTheWindowShowingTheCopy() async throws {
        try await assertTextRecoveryAction(.keepEditorCopy)
    }

    func testClosingAndReclaimingTheWindowRestoresTheTextRecoveryAction() {
        let session = DocumentSession(text: "draft", url: directory.appendingPathComponent("draft.md"))
        let id = registerTextRecovery(for: session)
        primary.setCurrentDocument(session)
        XCTAssertNil(second.workspaceMutationReconciliationPrompt)

        windows[0].performClose(nil)

        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.recoveryID, id)
        second.workspaceMutationReconciliationPrompt = nil
        XCTAssertNotNil(KeyWindowRouter.shared.claimOwner(primary))
        XCTAssertEqual(primary.workspaceMutationReconciliationPrompt?.recoveryID, id)
        primary.performWorkspaceMutationRecoverySecondaryAction()
        XCTAssertTrue(primary.shownSession === session)
    }

    func testClosingAndReclaimingAnotherWindowPreservesKeepEditorCopy() throws {
        let root = try makeRoot("blog")
        let session = DocumentSession(text: "draft", url: root.appendingPathComponent("a.md"))
        let id = try registerTrashRecovery(for: session, root: root)
        second.setCurrentDocument(session)
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.secondaryAction, .keepEditorCopy)

        windows[0].performClose(nil)

        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.recoveryID, id)
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.secondaryAction, .keepEditorCopy)
        XCTAssertNotNil(KeyWindowRouter.shared.claimOwner(primary))
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.secondaryAction, .keepEditorCopy)
    }

    func testClosingAndReclaimingAnotherWindowDoesNotOfferAShownTextCopy() {
        let session = DocumentSession(text: "draft", url: directory.appendingPathComponent("draft.md"))
        registerTextRecovery(for: session)
        second.setCurrentDocument(session)
        XCTAssertNil(second.workspaceMutationReconciliationPrompt)

        windows[0].performClose(nil)

        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertNil(second.workspaceMutationReconciliationPrompt)
        XCTAssertNotNil(KeyWindowRouter.shared.claimOwner(primary))
        XCTAssertNil(second.workspaceMutationReconciliationPrompt)
        XCTAssertNil(primary.nextWorkspaceMutationTextRecoverySession())
    }

    func testHomeWindowKeepsTheOperationCopyShownByItsSibling() throws {
        let root = try makeRoot("blog")
        let session = DocumentSession(text: "draft", url: root.appendingPathComponent("a.md"))
        registerTextRecovery(for: session)
        try registerTrashRecovery(for: session, root: root)
        second.setCurrentDocument(session)
        let blank = primary.shownSession

        primary.performWorkspaceMutationRecoverySecondaryAction()

        XCTAssertTrue(primary.shownSession === blank)
        XCTAssertTrue(second.shownSession === session)
        XCTAssertNil(primary.workspaceMutationRecoveryIDBySession[ObjectIdentifier(session)])
        XCTAssertEqual(second.missingFilePrompt?.fileURL, session.fileURL)
        XCTAssertNil(primary.missingFilePrompt)
    }

    func testDisplayedTextCleanupSurvivesAnUnrelatedCloseAndPromotion() {
        let session = DocumentSession(text: "draft", url: directory.appendingPathComponent("draft.md"))
        let id = registerTextRecovery(for: session)
        primary.workspaceMutationTextRecoveryContexts[ObjectIdentifier(session)]?.requiresExplicitStopTracking = true
        second.setCurrentDocument(session)

        windows[0].performClose(nil)

        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.secondaryAction, .stopTracking)
        XCTAssertNotNil(KeyWindowRouter.shared.claimOwner(primary))
        primary.promoteNextWorkspaceMutationRecoverySessionIfNeeded()
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.recoveryID, id)
        XCTAssertEqual(second.workspaceMutationReconciliationPrompt?.secondaryAction, .stopTracking)
    }

    func testAnUnseenCopyWaitsUntilTheDisplayedCopyLeavesItsWindow() {
        let shown = DocumentSession(text: "draft", url: directory.appendingPathComponent("a.md"))
        let waiting = DocumentSession(text: "other", url: directory.appendingPathComponent("b.md"))
        registerTextRecovery(for: shown)
        let id = registerTextRecovery(for: waiting)
        second.setCurrentDocument(shown)

        primary.refreshWorkspaceMutationReconciliationPrompt()

        XCTAssertNil(primary.workspaceMutationReconciliationPrompt)
        XCTAssertTrue(primary.nextWorkspaceMutationTextRecoverySession() === waiting)
        _ = clearTextRecovery(for: shown)
        second.setCurrentDocument(DocumentSession())
        XCTAssertEqual(primary.workspaceMutationReconciliationPrompt?.recoveryID, id)
    }

    func testCloseRefusalShowsMissingWarmDocumentWithoutReopeningIt() async throws {
        let session = try await backgroundDocument()
        let url = try XCTUnwrap(session.fileURL)
        try FileManager.default.removeItem(at: url)
        primary.markSessionDetachedFromMissingFile(session, url: url)

        try showCloseBlocker(session)

        XCTAssertEqual(primary.missingFilePrompt?.fileURL, url)
        XCTAssertEqual(session.text, "beta text")
    }

    func testCloseRefusalShowsQuarantinedWarmDocument() async throws {
        let session = try await backgroundDocument()
        primary.indeterminateWorkspaceMutationSessions.insert(ObjectIdentifier(session))

        try showCloseBlocker(session)
    }

    func testCloseRefusalRestoresWarmWriteReconciliation() async throws {
        let session = try await backgroundDocument()
        let identity = ObjectIdentifier(session)
        let location = try XCTUnwrap(primary.anchoredSessionFileBinding(for: session)?.location)
        primary.indeterminateSessionWrites[identity] = WorkspaceIndeterminateFileWrite(
            reason: .durabilityFailed, preparedMetadata: nil, recoveryArtifact: .none
        )
        primary.indeterminateSessionWriteContexts[identity] = IndeterminateSessionWriteContext(
            location: location, preparedSHA256Digest: "abcd"
        )

        try showCloseBlocker(session)

        XCTAssertEqual(primary.externalChangePrompt?.fileURL, location.fileURL)
        XCTAssertNotNil(primary.indeterminateSessionWrites[identity])
    }

    private func backgroundDocument() async throws -> DocumentSession {
        let root = try makeRoot("blog")
        try await open(primary, root: root)
        primary.workspaceWatcher?.stop()
        primary.openWorkspaceFile(root.appendingPathComponent("b.md"))
        let session = primary.shownSession
        XCTAssertEqual(session.fileURL?.lastPathComponent, "b.md")
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        XCTAssertFalse(primary.shownSession === session)
        return session
    }

    private func showCloseBlocker(_ session: DocumentSession) throws {
        windows[0].performClose(nil)
        let refusal = try XCTUnwrap(primary.presentedError)
        XCTAssertEqual(refusal.title, "Could Not Close Window")
        let show = try XCTUnwrap(refusal.showWindow)
        primary.dismissError()
        show()
        XCTAssertTrue(primary.shownSession === session)
        XCTAssertNil(primary.presentedError)
    }

    private func assertTextRecoveryAction(_ action: WorkspaceMutationRecoverySecondaryAction) async throws {
        _ = try await showSharedA()
        let before = second.shownSession
        let recoveryID = registerTextRecovery(for: primary.shownSession)
        second.workspaceMutationReconciliationPrompt = try WorkspaceMutationReconciliationPrompt(
            recoveryID: recoveryID, operation: .textRecovery,
            sourceURL: XCTUnwrap(primary.shownSession.fileURL), secondaryAction: action
        )

        second.performWorkspaceMutationRecoverySecondaryAction()

        assertFocusedPrimary(leaving: before)
    }

    func testTrashRecoveryShowEditorCopyFocusesTheWindowShowingTheCopy() async throws {
        let root = try await showSharedA()
        let before = second.shownSession
        let recoveryID = try registerTrashRecovery(for: primary.shownSession, root: root)
        second.workspaceMutationReconciliationPrompt = try WorkspaceMutationReconciliationPrompt(
            recoveryID: recoveryID, operation: .trash,
            sourceURL: XCTUnwrap(primary.shownSession.fileURL), secondaryAction: .showEditorCopy
        )

        second.performWorkspaceMutationRecoverySecondaryAction()

        assertFocusedPrimary(leaving: before)
    }

    /// Promotion is not a user request: the copy stays in window 1 and nothing moves focus.
    func testRecoveryPromotionLeavesACopyShownInAnotherWindow() async throws {
        let root = try await showSharedA()
        let before = second.shownSession
        registerTextRecovery(for: primary.shownSession)

        second.promoteNextWorkspaceMutationRecoverySessionIfNeeded()

        assertStaysInPrimary(leaving: before)
        _ = clearTextRecovery(for: primary.shownSession)

        try registerTrashRecovery(for: primary.shownSession, root: root)
        second.promoteNextWorkspaceMutationRecoverySessionIfNeeded()

        assertStaysInPrimary(leaving: before)
    }

    /// Window 2 trashes a file whose edited copy window 1 shows: the detached copy stays there.
    func testTrashCompletionLeavesADetachedCopyShownInAnotherWindow() async throws {
        let root = try await showSharedA()
        let before = second.shownSession
        let session = primary.shownSession
        let record = try trashRecord(for: session, root: root, initialVersion: session.version + 1)

        second.finishWorkspaceTrash([record])

        assertStaysInPrimary(leaving: before)
    }

    /// A reload that would select the first file selects nothing when window 1 shows it.
    func testAReloadDoesNotSelectAFileShownInAnotherWindow() async throws {
        let root = try makeRoot("blog", files: ["a.md": "alpha text"])
        try await openPair(root: root)
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        try await waitUntil("window 1 shows a.md") { self.primary.shownSession.fileURL?.lastPathComponent == "a.md" }
        let before = second.shownSession
        XCTAssertNil(before.fileURL)

        try await second.reloadWorkspaceTree(root: root, selectFirstIfNeeded: true)

        assertStaysInPrimary(leaving: before)
        XCTAssertNil(second.workspaceTree?.selectedNodeID)
    }

    // MARK: - Fixture

    private func showSharedA() async throws -> URL {
        let root = try makeRoot("blog")
        try await openPair(root: root)
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        try await waitUntil("window 1 shows a.md") {
            self.primary.shownSession.fileURL?.lastPathComponent == "a.md"
        }
        XCTAssertNil(primary.presentedError)
        return root
    }

    private func assertFocusedPrimary(
        leaving before: DocumentSession,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            KeyWindowRouter.shared.focusedWindowState === primary.windowState,
            "window 1 was not brought forward",
            file: file,
            line: line
        )
        XCTAssertTrue(second.shownSession === before, "window 2 changed its document", file: file, line: line)
        XCTAssertNil(second.presentedError, "window 2 presented an error", file: file, line: line)
    }

    @discardableResult
    private func registerTextRecovery(for session: DocumentSession) -> UUID {
        let identity = ObjectIdentifier(session)
        let recoveryID = UUID()
        let url = session.fileURL ?? directory.appendingPathComponent("a.md")
        primary.unanchoredManagedSessionOwnershipProofs[identity] = .unavailable(fileURL: url)
        primary.workspaceMutationTextRecoverySessions[recoveryID] = session
        primary.workspaceMutationTextRecoveryContexts[identity] = WorkspaceMutationTextRecoveryContext(
            recoveryID: recoveryID, originalURL: url, fileKind: .markdown,
            reason: .trash, persistedRevision: session.version
        )
        return recoveryID
    }

    private func clearTextRecovery(for session: DocumentSession) -> Bool {
        let identity = ObjectIdentifier(session)
        primary.unanchoredManagedSessionOwnershipProofs[identity] = nil
        guard let context = primary.workspaceMutationTextRecoveryContexts.removeValue(forKey: identity) else {
            return false
        }
        primary.workspaceMutationTextRecoverySessions[context.recoveryID] = nil
        return true
    }

    private func trashRecord(
        for session: DocumentSession,
        root: URL,
        initialVersion: Int
    ) throws -> AppState.WorkspaceTrashSessionRecord {
        let url = try XCTUnwrap(session.fileURL)
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let location = try authority.location(relativePath: url.lastPathComponent)
        let read = try MarkdownFileStore().loadResult(at: location)
        return AppState.WorkspaceTrashSessionRecord(
            session: session, oldLocation: location, oldURL: url,
            identity: read.metadata.identity, sha256Digest: read.sha256Digest,
            initialVersion: initialVersion, deferredExternalResolution: nil,
            hadExternalDiskInspection: false
        )
    }

    @discardableResult
    private func registerTrashRecovery(for session: DocumentSession, root: URL) throws -> UUID {
        let identity = ObjectIdentifier(session)
        let recoveryID = UUID()
        let record = try trashRecord(for: session, root: root, initialVersion: session.version)
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        primary.workspaceMutationRecoveries[recoveryID] = try .trash(WorkspaceTrashRecoveryContext(
            id: recoveryID, source: record.oldLocation,
            expectation: WorkspaceNoFollowItemInspector.inspect(at: record.oldLocation),
            sourceParentExpectation: authority.directoryMutationExpectation,
            reason: .durabilityFailed, recoveryLocation: nil, reportedTrashURL: nil,
            reportedTrashBookmarkData: nil, reportedTrashAuthorityLocation: nil,
            cleanupState: .notCreated, actualStagedExpectation: nil, actualStagedEntryRecoveryLocation: nil,
            records: [record], remainingSessionIDs: [identity]
        ))
        primary.workspaceMutationRecoveryIDBySession[identity] = recoveryID
        return recoveryID
    }

    private func assertStaysInPrimary(
        leaving before: DocumentSession,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(second.shownSession === before, "window 2 changed its document", file: file, line: line)
        XCTAssertNil(second.presentedError, "window 2 presented an error", file: file, line: line)
        XCTAssertNil(KeyWindowRouter.shared.focusedWindowState, "focus moved", file: file, line: line)
        XCTAssertFalse(
            primary.registry.connectedWindows.filter { $0.shownSession === primary.shownSession }.count > 1,
            "two windows show one session",
            file: file,
            line: line
        )
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        windows.append(window)
        return window
    }
}
