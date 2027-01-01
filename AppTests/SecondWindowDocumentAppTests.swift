import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// What one window may do with a document that another window or its folder holds.
@MainActor
final class SecondWindowDocumentAppTests: XCTestCase {
    private var directory: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "SecondWindowDocument-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Recovery copies

    func testClosingAMissingFileOfAnotherWindowOffersTheNextRecovery() throws {
        let fixture = try makeMissingFileInBothWindows()
        let appState = fixture.appState, session = fixture.first
        let waiting = addWaitingRecovery(to: fixture)

        appState.closeMissingFile()

        XCTAssertTrue(appState.shownSession === waiting)
        XCTAssertTrue(fixture.secondWindow.shownSession === session)
        XCTAssertEqual(session.text, "unsaved")
    }

    func testAClosedDocumentOfAnotherWindowDoesNotComeBack() throws {
        for hasWaitingDocument in [true, false] {
            let fixture = try makeMissingFileInBothWindows()
            let appState = fixture.appState, session = fixture.first
            if hasWaitingDocument { _ = addWaitingRecovery(to: fixture) }

            appState.closeMissingFile()
            if hasWaitingDocument { appState.closeMissingFile() }

            XCTAssertNil(appState.shownSession.fileURL)
            XCTAssertNil(appState.registry.workspaceMutationReconciliationPrompt)
            appState.setCurrentDocument(fixture.third)
            XCTAssertNil(appState.registry.workspaceMutationReconciliationPrompt)
            XCTAssertTrue(fixture.secondWindow.shownSession === session)
            XCTAssertEqual(session.text, "unsaved")
        }
    }

    func testStopTrackingStaysOfferedWhileAnotherWindowShowsTheDocument() throws {
        let fixture = try makeMissingFileInBothWindows()
        let appState = fixture.appState, id = ObjectIdentifier(fixture.first)
        appState.workspaceMutationTextRecoveryContexts[id]?.requiresExplicitStopTracking = true

        appState.closeMissingFile()

        XCTAssertNil(appState.shownSession.fileURL)
        let prompt = appState.registry.workspaceMutationReconciliationPrompt
        XCTAssertEqual(prompt?.recoveryID, appState.workspaceMutationTextRecoveryContexts[id]?.recoveryID)
        XCTAssertEqual(prompt?.secondaryAction, .stopTracking)
    }

    func testARecoveryCopyIsOfferedAgainWhenItsWindowCloses() {
        for closesTheAppOwnedWindow in [true, false] {
            let primary = makePrimary()
            _ = KeyWindowRouter.shared.claimOwner(primary)
            let second = primary.makeSiblingFacade(admitsFileOperations: true)
            let closing = closesTheAppOwnedWindow ? primary : second
            let staying = closesTheAppOwnedWindow ? second : primary
            let url = directory.appendingPathComponent("rescued.md")
            let session = DocumentSession(text: "rescued", url: url, fileKind: .markdown, isDirty: true)
            let recoveryID = addTextRecovery(for: session, at: url, to: primary)
            closing.setCurrentDocument(session)
            staying.refreshWorkspaceMutationReconciliationPrompt()
            XCTAssertNil(primary.registry.workspaceMutationReconciliationPrompt)

            KeyWindowRouter.shared.closeFacade(closing)

            XCTAssertEqual(primary.registry.workspaceMutationReconciliationPrompt?.recoveryID, recoveryID)
            XCTAssertEqual(staying.workspaceMutationRecoveryBannerPlacement, .global)

            staying.performWorkspaceMutationRecoverySecondaryAction()
            XCTAssertTrue(staying.shownSession === session)
            XCTAssertNotNil(staying.windowState.missingFilePrompt)
            staying.closeMissingFile()

            XCTAssertNil(staying.shownSession.fileURL)
            XCTAssertFalse(primary.registry.isShownByAnyWindow(session))
            XCTAssertNil(primary.registry.workspaceMutationReconciliationPrompt)
            XCTAssertTrue(primary.workspaceMutationTextRecoverySessions.isEmpty)
            KeyWindowRouter.shared.resetForTesting()
        }
    }

    /// Only the home window shows the banner, whichever window noticed a change.
    func testTheRecoveryBannerSpeaksForTheHomeWindow() {
        let home = makePrimary()
        let second = home.makeSiblingFacade(admitsFileOperations: true)
        func recovery(_ name: String) -> (session: DocumentSession, id: UUID) {
            let url = directory.appendingPathComponent(name)
            let session = DocumentSession(text: name, url: url, fileKind: .markdown, isDirty: true)
            return (session, addTextRecovery(for: session, at: url, to: home))
        }
        let shown = recovery("a-shown.md"), waiting = recovery("b-waiting.md")
        second.setCurrentDocument(shown.session)

        second.refreshWorkspaceMutationReconciliationPrompt()
        XCTAssertEqual(home.registry.workspaceMutationReconciliationPrompt?.recoveryID, waiting.id)

        // Unsaved text comes before the cleanup that another window's document needs.
        home.workspaceMutationTextRecoveryContexts[ObjectIdentifier(shown.session)]?.requiresExplicitStopTracking = true
        second.refreshWorkspaceMutationReconciliationPrompt()
        XCTAssertEqual(home.registry.workspaceMutationReconciliationPrompt?.recoveryID, waiting.id)

        home.setCurrentDocument(waiting.session)
        XCTAssertEqual(home.registry.workspaceMutationReconciliationPrompt?.recoveryID, shown.id)
        XCTAssertEqual(home.registry.workspaceMutationReconciliationPrompt?.secondaryAction, .stopTracking)
    }

    // MARK: - Files of another window's folder

    /// The folder of the other window owns the document, so this window cannot show it alone.
    /// The refusal used to come after this window's own folder was closed.
    func testOpeningAFileOfAnotherWindowsFolderKeepsThisWindowsWorkspace() async throws {
        for otherWindowStillShowsIt in [true, false] {
            let name = otherWindowStillShowsIt ? "shown" : "hidden"
            let primary = makePrimary()
            let second = primary.makeSiblingFacade(admitsFileOperations: true)
            let root = try makeRoot("\(name)-root", file: "B.md", contents: "beta\n")
            let otherRoot = try makeRoot("\(name)-other", file: "top.md", contents: "top\n")
            let nested = try makeRoot("\(name)-other/sub", file: "C.md", contents: "gamma\n")
                .appendingPathComponent("C.md")
            try primary.openWorkspace(url: root, rememberAsLastOpened: false)
            try second.openWorkspace(url: otherRoot, rememberAsLastOpened: false)
            try await waitUntilInstalled([primary, second])
            defer {
                primary.closeWorkspace()
                second.closeWorkspace()
            }
            primary.openWorkspaceFile(root.appendingPathComponent("B.md"))
            second.openWorkspaceFile(nested)
            XCTAssertEqual(second.shownSession.text, "gamma\n")
            if !otherWindowStillShowsIt { second.openWorkspaceFile(otherRoot.appendingPathComponent("top.md")) }
            let shown = (primary.shownSession, second.shownSession)

            XCTAssertThrowsError(try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false))

            XCTAssertEqual(primary.workspaceRootURL?.lastPathComponent, "\(name)-root")
            XCTAssertTrue(primary.shownSession === shown.0)
            XCTAssertTrue(second.shownSession === shown.1)
        }
    }

    /// Leaving a shared folder keeps its documents, so the same file cannot open alone either.
    func testOpeningANestedFileOfASharedFolderKeepsTheWorkspace() async throws {
        let primary = makePrimary()
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        let root = try makeRoot("shared", file: "top.md", contents: "top\n")
        let nested = try makeRoot("shared/sub", file: "C.md", contents: "gamma\n").appendingPathComponent("C.md")
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        try second.openWorkspace(url: root, rememberAsLastOpened: false)
        try await waitUntilInstalled([primary, second])
        defer {
            primary.closeWorkspace()
            second.closeWorkspace()
        }
        primary.openWorkspaceFile(nested)
        let gamma = primary.shownSession
        XCTAssertEqual(gamma.text, "gamma\n")

        XCTAssertThrowsError(try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false))

        XCTAssertEqual(primary.workspaceRootURL?.lastPathComponent, "shared")
        XCTAssertTrue(primary.shownSession === gamma)
    }

    /// Only this window holds the folder: closing it releases the document, which then opens alone.
    func testOpeningANestedFileOfThisWindowsOwnFolderStillWorks() async throws {
        let primary = makePrimary()
        let root = try makeRoot("own", file: "top.md", contents: "top\n")
        let nested = try makeRoot("own/sub", file: "C.md", contents: "gamma\n").appendingPathComponent("C.md")
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        try await waitUntilInstalled([primary])
        primary.openWorkspaceFile(nested)

        try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false)

        XCTAssertNil(primary.workspaceRootURL)
        XCTAssertEqual(primary.shownSession.text, "gamma\n")
    }

    func testOpeningAFileWithAPendingRecoveryInAnotherFolderKeepsTheWorkspace() async throws {
        for otherWindowShowsIt in [false, true] {
            let primary = makePrimary()
            let second = primary.makeSiblingFacade(admitsFileOperations: true)
            let root = try makeRoot("open-\(otherWindowShowsIt)", file: "top.md", contents: "top\n")
            let elsewhere = try makeRoot("elsewhere-\(otherWindowShowsIt)", file: "x.md", contents: "x\n")
            let file = elsewhere.appendingPathComponent("x.md")
            try primary.openWorkspace(url: root, rememberAsLastOpened: false)
            if otherWindowShowsIt {
                try second.openWorkspace(url: elsewhere, rememberAsLastOpened: false)
                try await waitUntilInstalled([second])
                second.openWorkspaceFile(file)
                XCTAssertEqual(second.shownSession.text, "x\n")
            }
            try await waitUntilInstalled([primary])
            let recoveryID = UUID()
            primary.registry.workspaceMutationRecoveries[recoveryID] = try .creation(WorkspaceCreationRecoveryContext(
                id: recoveryID, destination: WorkspaceFileSystemRootAuthority(rootURL: elsewhere)
                    .location(relativePath: "x.md"),
                kind: .file, parentExpectation: nil, isPlanned: false, reason: .namespaceChanged,
                recoveryState: .unknown
            ))

            XCTAssertThrowsError(try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false))

            XCTAssertEqual(primary.workspaceRootURL?.lastPathComponent, root.lastPathComponent)
            primary.registry.workspaceMutationRecoveries[recoveryID] = nil
            primary.closeWorkspace()
            second.closeWorkspace()
        }
    }

    // MARK: - Support

    private func makePrimary() -> AppState {
        AppState(shouldRestoreLastOpenedFile: false, userDefaults: defaults)
    }

    private func makeRoot(_ name: String, file: String, contents: String) throws -> URL {
        let root = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: root.appendingPathComponent(file))
        return root
    }

    private func waitUntilInstalled(_ facades: [AppState]) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !facades.allSatisfy({
            $0.workspaceInstalledCaptureGeneration == $0.workspaceGeneration && $0.workspaceSearchRootAuthority != nil
        }) {
            guard ContinuousClock.now < deadline else { return XCTFail("The folders did not install") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeMissingFileInBothWindows() throws -> SecondWindowRegistryFixture {
        let fixture = try SecondWindowRegistryFixture.make(testCase: self)
        fixture.secondWindow.shownSession = fixture.first
        fixture.appState.replaceDocumentText("unsaved", in: fixture.first)
        try FileManager.default.removeItem(at: fixture.firstURL)
        fixture.appState.markSessionDetachedFromMissingFile(fixture.first, url: fixture.firstURL)
        addTextRecovery(for: fixture.first, at: fixture.firstURL, to: fixture.appState)
        return fixture
    }

    private func addWaitingRecovery(to fixture: SecondWindowRegistryFixture) -> DocumentSession {
        let url = fixture.root.appendingPathComponent("waiting.md")
        let session = DocumentSession(text: "rescued", url: url, fileKind: .markdown, isDirty: true)
        addTextRecovery(for: session, at: url, to: fixture.appState)
        return session
    }

    @discardableResult
    private func addTextRecovery(for session: DocumentSession, at url: URL, to appState: AppState) -> UUID {
        let recoveryID = UUID(), id = ObjectIdentifier(session)
        appState.workspaceMutationTextRecoveryContexts[id] = WorkspaceMutationTextRecoveryContext(
            recoveryID: recoveryID, originalURL: url, fileKind: .markdown, reason: .trash, persistedRevision: 1
        )
        appState.workspaceMutationTextRecoverySessions[recoveryID] = session
        appState.unanchoredManagedSessionOwnershipProofs[id] = .unavailable(fileURL: url)
        appState.detachedSessionURLs.insert(url)
        return recoveryID
    }
}
