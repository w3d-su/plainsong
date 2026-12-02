@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import XCTest

/// A text-recovery copy restored at launch has no write authority for its vanished file
/// (`.unavailable` ownership). Opening a folder or another file replaces the shown document,
/// so the replacement must refuse with the missing-file guidance and keep the copy, as it
/// does for a document that detached during the session, instead of reporting a cached
/// session mismatch.
@MainActor
final class RestoredRecoveryCopyReplacementTests: XCTestCase {
    func testOpeningAFolderKeepsTheRestoredRecoveryCopyAndNamesTheMissingFile() throws {
        let fixture = try RestoredRecoveryCopyFixture()
        defer { fixture.cleanUp() }
        let appState = fixture.relaunch()
        let recovered = try fixture.assertRestoredCopy(in: appState)

        XCTAssertThrowsError(
            try appState.open(
                url: fixture.workspaceURL,
                rememberAsLastOpened: true,
                preserveWorkspace: false
            )
        ) { error in
            fixture.assertMissingFileRefusal(error)
        }

        try fixture.assertCopyKept(recovered, in: appState)
        XCTAssertNil(appState.workspaceRootURL)
    }

    func testOpeningAnUnrelatedFileKeepsTheRestoredRecoveryCopyAndNamesTheMissingFile() throws {
        let fixture = try RestoredRecoveryCopyFixture()
        defer { fixture.cleanUp() }
        let appState = fixture.relaunch()
        let recovered = try fixture.assertRestoredCopy(in: appState)

        XCTAssertThrowsError(
            try appState.open(
                url: fixture.unrelatedFileURL,
                rememberAsLastOpened: true,
                preserveWorkspace: false
            )
        ) { error in
            fixture.assertMissingFileRefusal(error)
        }

        try fixture.assertCopyKept(recovered, in: appState)
    }

    func testSavingTheRestoredRecoveryCopyNamesTheMissingFileAndWritesNothing() throws {
        let fixture = try RestoredRecoveryCopyFixture()
        defer { fixture.cleanUp() }
        let appState = fixture.relaunch()
        let recovered = try fixture.assertRestoredCopy(in: appState)

        XCTAssertThrowsError(try appState.saveCurrentDocument()) { error in
            fixture.assertMissingFileRefusal(error)
        }

        try fixture.assertCopyKept(recovered, in: appState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.missingURL.path))
    }

    /// Save refuses the restored copy in the order it refuses a document that detached during
    /// the session: editor source still on its way to the session comes before the missing file.
    func testSavingTheRestoredRecoveryCopyReportsPendingEditorSourceFirst() throws {
        let fixture = try RestoredRecoveryCopyFixture()
        defer { fixture.cleanUp() }
        let appState = fixture.relaunch()
        let recovered = try fixture.assertRestoredCopy(in: appState)
        let installation = EditorDocumentBindingInstallation(
            bindingID: EditorDocumentBindingID(),
            installationID: EditorDocumentBindingInstallationID()
        )
        appState.pendingEditorSourceInstallations[installation] = recovered
        defer { appState.pendingEditorSourceInstallations[installation] = nil }

        XCTAssertThrowsError(try appState.saveCurrentDocument()) { error in
            guard case let .pendingEditorSource(url)? = error as? AppStateError else {
                return XCTFail("Expected pendingEditorSource, got \(error)")
            }
            XCTAssertEqual(url, fixture.missingURL)
        }

        try fixture.assertCopyKept(recovered, in: appState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.missingURL.path))
    }

    /// Stop Tracking removes the persisted record, so the editor holds the only copy. The
    /// replacement still refuses with the same guidance.
    func testOpeningAFolderKeepsAStopTrackedRestoredCopy() throws {
        let fixture = try RestoredRecoveryCopyFixture()
        defer { fixture.cleanUp() }
        let appState = fixture.relaunch()
        let recovered = try fixture.assertRestoredCopy(in: appState)
        fixture.recoveryStore.removeError = CocoaError(.fileWriteUnknown)
        appState.closeMissingFile()
        XCTAssertEqual(
            appState.workspaceMutationReconciliationPrompt?.secondaryAction,
            .stopTracking
        )
        appState.performWorkspaceMutationRecoverySecondaryAction()
        XCTAssertNil(appState.workspaceMutationTextRecoveryContexts[ObjectIdentifier(recovered)])
        XCTAssertTrue(appState.shownSession === recovered)

        XCTAssertThrowsError(
            try appState.open(
                url: fixture.workspaceURL,
                rememberAsLastOpened: true,
                preserveWorkspace: false
            )
        ) { error in
            fixture.assertMissingFileRefusal(error)
        }

        XCTAssertTrue(appState.shownSession === recovered)
        XCTAssertEqual(recovered.text, fixture.recoveredSource)
        XCTAssertTrue(recovered.isDirty)
        XCTAssertEqual(appState.missingFilePrompt?.fileURL, fixture.missingURL)
        XCTAssertNil(appState.workspaceRootURL)
    }

    /// Close Without Saving discards the copy and its record; the folder then opens.
    func testClosingTheRestoredRecoveryCopyLetsTheFolderOpen() throws {
        let fixture = try RestoredRecoveryCopyFixture()
        defer { fixture.cleanUp() }
        let appState = fixture.relaunch()
        _ = try fixture.assertRestoredCopy(in: appState)

        appState.closeMissingFile()
        XCTAssertTrue(fixture.recoveryStore.records.isEmpty)

        try appState.open(
            url: fixture.workspaceURL,
            rememberAsLastOpened: true,
            preserveWorkspace: false
        )
        XCTAssertEqual(appState.workspaceRootURL, fixture.workspaceURL)
    }
}

@MainActor
private final class RestoredRecoveryCopyFixture {
    let rootURL: URL
    let workspaceURL: URL
    let missingURL: URL
    let unrelatedFileURL: URL
    let recoveredSource = "Edited after Keep Editor Copy e\u{0301} 👩🏽‍💻"
    let record: WorkspaceMutationTextRecoveryRecord
    let recoveryStore: RestoredRecoveryCopyTextStore
    private let userDefaultsSuiteName: String
    private let userDefaults: UserDefaults

    init() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoredRecoveryCopyReplacementTests")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        workspaceURL = rootURL.appendingPathComponent("workspace", isDirectory: true)
        missingURL = workspaceURL.appendingPathComponent("trashme.md")
        unrelatedFileURL = rootURL.appendingPathComponent("unrelated.md")
        try FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        try "Kept".write(
            to: workspaceURL.appendingPathComponent("kept.md"),
            atomically: false,
            encoding: .utf8
        )
        try "Unrelated".write(to: unrelatedFileURL, atomically: false, encoding: .utf8)
        record = WorkspaceMutationTextRecoveryRecord(
            originalURL: missingURL,
            fileKind: .markdown,
            source: recoveredSource,
            revision: 4,
            reason: .trash
        )
        recoveryStore = RestoredRecoveryCopyTextStore(records: [record])
        userDefaultsSuiteName = "RestoredRecoveryCopyReplacementTests.\(UUID().uuidString)"
        userDefaults = try XCTUnwrap(UserDefaults(suiteName: userDefaultsSuiteName))
    }

    /// The next launch: the stores load the persisted record and launch restoration shows it.
    func relaunch() -> AppState {
        let appState = AppState(
            lastOpenedFileStore: RestoredRecoveryCopyLastOpenedStore(),
            recentItemStore: RestoredRecoveryCopyRecentItemStore(),
            workspaceMutationOperationRecoveryStore: RestoredRecoveryCopyOperationStore(),
            workspaceMutationTextRecoveryStore: recoveryStore,
            shouldRestoreLastOpenedFile: true,
            userDefaults: userDefaults
        )
        appState.restoreLastOpenedFileIfNeeded()
        return appState
    }

    func assertRestoredCopy(
        in appState: AppState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> DocumentSession {
        let session = appState.shownSession
        XCTAssertEqual(session.text, recoveredSource, file: file, line: line)
        XCTAssertTrue(session.isDirty, file: file, line: line)
        XCTAssertEqual(appState.missingFilePrompt?.fileURL, missingURL, file: file, line: line)
        XCTAssertEqual(
            appState.unanchoredManagedSessionOwnershipProofs[ObjectIdentifier(session)],
            .unavailable(fileURL: missingURL),
            file: file,
            line: line
        )
        XCTAssertNotNil(
            appState.workspaceMutationTextRecoveryContexts[ObjectIdentifier(session)],
            file: file,
            line: line
        )
        return session
    }

    func assertMissingFileRefusal(
        _ error: Error,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .missingFile(url)? = error as? AppStateError else {
            return XCTFail("Expected missingFile, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(url, missingURL, file: file, line: line)
        XCTAssertEqual(
            error.localizedDescription,
            "trashme.md is no longer on disk. Save a copy or close it.",
            file: file,
            line: line
        )
    }

    func assertCopyKept(
        _ session: DocumentSession,
        in appState: AppState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertTrue(appState.shownSession === session, file: file, line: line)
        XCTAssertEqual(session.text, recoveredSource, file: file, line: line)
        XCTAssertTrue(session.isDirty, file: file, line: line)
        XCTAssertEqual(appState.missingFilePrompt?.fileURL, missingURL, file: file, line: line)
        XCTAssertEqual(
            appState.workspaceMutationTextRecoveryContexts[ObjectIdentifier(session)]?.recoveryID,
            record.id,
            file: file,
            line: line
        )
        XCTAssertEqual(recoveryStore.records[record.id]?.source, recoveredSource, file: file, line: line)
    }

    func cleanUp() {
        userDefaults.removePersistentDomain(forName: userDefaultsSuiteName)
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private final class RestoredRecoveryCopyTextStore: WorkspaceMutationTextRecoveryPersisting {
    private(set) var records: [UUID: WorkspaceMutationTextRecoveryRecord]
    var removeError: Error?

    init(records: [WorkspaceMutationTextRecoveryRecord]) {
        self.records = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
    }

    func load() throws -> [WorkspaceMutationTextRecoveryRecord] {
        Array(records.values)
    }

    func upsert(_ record: WorkspaceMutationTextRecoveryRecord) throws {
        records[record.id] = record
    }

    func remove(id: UUID) throws {
        if let removeError { throw removeError }
        records[id] = nil
    }

    func quarantine(id: UUID) throws {
        records[id] = nil
    }
}

private final class RestoredRecoveryCopyOperationStore: WorkspaceOperationRecoveryPersisting {
    func load() throws -> [WorkspaceMutationOperationRecoveryRecord] {
        []
    }

    func upsert(_: WorkspaceMutationOperationRecoveryRecord) throws {}

    func remove(id _: UUID) throws {}
}

private final class RestoredRecoveryCopyLastOpenedStore: LastOpenedFilePersisting {
    func save(_: URL) throws {}

    func restore() throws -> URL? {
        nil
    }
}

private final class RestoredRecoveryCopyRecentItemStore: RecentItemPersisting {
    func save(_: URL) throws {}

    func restore() throws -> [URL] {
        []
    }
}
