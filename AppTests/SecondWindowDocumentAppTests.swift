import Foundation
import MarkdownCore
@testable import Plainsong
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

    // MARK: - Files of this window's own folder

    /// Only this window holds the folder: closing it releases the document, which then opens alone.
    func testOpeningANestedFileOfThisWindowsOwnFolderStillWorks() async throws {
        let primary = makePrimary()
        let root = try makeRoot("own", file: "top.md", contents: "top\n")
        let nested = try makeRoot("own/sub", file: "C.md", contents: "gamma\n").appendingPathComponent("C.md")
        _ = WorkspaceFixtureEventSettle.settle(root: root)
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        try await waitUntilInstalled([primary])
        // Folder-first ordering may have selected C.md during the initial scan.
        primary.openWorkspaceFile(root.appendingPathComponent("top.md"))
        XCTAssertNil(primary.presentedError)
        XCTAssertEqual(primary.workspaceTree?.selectedNode?.relativePath, "top.md")
        XCTAssertEqual(primary.shownSession.text, "top\n")

        primary.openWorkspaceFile(nested)

        XCTAssertNil(primary.presentedError)
        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertEqual(primary.shownSession.fileURL?.standardizedFileURL, nested.standardizedFileURL)
        XCTAssertEqual(primary.shownSession.text, "gamma\n")
        XCTAssertEqual(primary.workspaceTree?.selectedNode?.relativePath, "sub/C.md")

        try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false)

        XCTAssertNil(primary.presentedError)
        XCTAssertNil(primary.workspaceRootURL)
        XCTAssertEqual(primary.shownSession.fileURL?.standardizedFileURL, nested.standardizedFileURL)
        XCTAssertEqual(primary.shownSession.text, "gamma\n")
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
        let deadline = ContinuousClock.now + .seconds(10)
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

    private func addTextRecovery(for session: DocumentSession, at url: URL, to appState: AppState) {
        let recoveryID = UUID(), id = ObjectIdentifier(session)
        appState.workspaceMutationTextRecoveryContexts[id] = WorkspaceMutationTextRecoveryContext(
            recoveryID: recoveryID, originalURL: url, fileKind: .markdown, reason: .trash, persistedRevision: 1
        )
        appState.workspaceMutationTextRecoverySessions[recoveryID] = session
        appState.unanchoredManagedSessionOwnershipProofs[id] = .unavailable(fileURL: url)
        appState.detachedSessionURLs.insert(url)
    }
}
