import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// A missing-file Save Copy whose write is indeterminate quarantines the session at its
/// destination with no write authority: the quarantine clears the binding and the proof. A
/// plain Save must still name the reconciliation that destination needs, whether it is still
/// missing or a file has since appeared there, and must not enter the writer again.
@MainActor
final class QuarantinedSaveCopySaveTests: XCTestCase {
    func testSavingAQuarantinedCopyWithAMissingDestinationRequiresReconciliation() throws {
        let fixture = try makeQuarantinedSaveCopy()
        let appState = fixture.appState
        XCTAssertTrue(appState.detachedSessionURLs.contains(fixture.stateURL))
        XCTAssertEqual(appState.missingFilePrompt?.fileURL, fixture.stateURL)

        XCTAssertThrowsError(try appState.saveCurrentDocument()) { error in
            XCTAssertEqual(
                error as? MarkdownFileStoreError,
                .writeRequiresReconciliation(fixture.stateURL, fixture.indeterminate),
                "The quarantine, not the missing destination, must refuse this save: \(error)"
            )
        }

        fixture.assertQuarantineKept()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destinationURL.path))
    }

    func testSavingAQuarantinedCopyWhoseDestinationAppearedRequiresReconciliation() throws {
        let fixture = try makeQuarantinedSaveCopy()
        let appState = fixture.appState
        try Data("uncertain committed bytes".utf8).write(to: fixture.destinationURL)
        appState.refreshIndeterminateFileWriteReconciliation(for: fixture.session)
        XCTAssertFalse(appState.detachedSessionURLs.contains(fixture.stateURL))
        XCTAssertNil(appState.missingFilePrompt)
        XCTAssertEqual(appState.externalChangePrompt?.fileURL, fixture.stateURL)

        XCTAssertThrowsError(try appState.saveCurrentDocument()) { error in
            XCTAssertEqual(
                error as? MarkdownFileStoreError,
                .writeRequiresReconciliation(fixture.stateURL, fixture.indeterminate),
                "The quarantine, not the missing write authority, must refuse this save: \(error)"
            )
        }

        fixture.assertQuarantineKept()
        XCTAssertEqual(
            try String(contentsOf: fixture.destinationURL, encoding: .utf8),
            "uncertain committed bytes"
        )
    }

    @MainActor
    private struct QuarantinedSaveCopy {
        let appState: AppState
        let session: DocumentSession
        let destinationURL: URL
        let stateURL: URL
        let indeterminate: WorkspaceIndeterminateFileWrite
        let writerEntries: () -> Int

        func assertQuarantineKept(file: StaticString = #filePath, line: UInt = #line) {
            let sessionIdentity = ObjectIdentifier(session)
            XCTAssertEqual(writerEntries(), 1, "Save must not enter the writer", file: file, line: line)
            XCTAssertEqual(
                appState.indeterminateSessionWrites[sessionIdentity],
                indeterminate,
                file: file,
                line: line
            )
            XCTAssertNil(appState.anchoredSessionFileBinding(for: session), file: file, line: line)
            XCTAssertNil(
                appState.unanchoredManagedSessionOwnershipProofs[sessionIdentity],
                file: file,
                line: line
            )
            XCTAssertTrue(appState.shownSession === session, file: file, line: line)
            XCTAssertEqual(session.text, "unsaved A", file: file, line: line)
            XCTAssertTrue(session.isDirty, file: file, line: line)
        }
    }

    /// A detached document's Save Copy to an outside folder whose write comes back
    /// indeterminate: the session is then quarantined at the still-missing destination.
    private func makeQuarantinedSaveCopy() throws -> QuarantinedSaveCopy {
        let sourceRoot = try makeTemporaryDirectory()
        let destinationRoot = try makeTemporaryDirectory()
        let missingURL = sourceRoot.appendingPathComponent("missing.md").standardizedFileURL
        let destinationURL = destinationRoot.appendingPathComponent("recovered.md").standardizedFileURL
        let session = DocumentSession(
            text: "unsaved A",
            url: missingURL,
            fileKind: .markdown,
            isDirty: true
        )
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        appState.registry.sessionCache[missingURL] = session
        appState.detachedSessionURLs.insert(missingURL)
        appState.missingFilePrompt = AppState.MissingFilePrompt(fileURL: missingURL)
        let indeterminate = WorkspaceIndeterminateFileWrite(
            reason: .durabilityFailed,
            preparedMetadata: nil,
            recoveryArtifact: .none
        )
        var writerEntries = 0
        appState.anchoredFileSaveOverride = { _, _, expectation in
            writerEntries += 1
            XCTAssertEqual(expectation, .missing)
            return .committedButIndeterminate(indeterminate)
        }

        XCTAssertThrowsError(try appState.saveDetachedCurrentDocument(to: destinationURL))

        let sessionIdentity = ObjectIdentifier(session)
        XCTAssertEqual(appState.indeterminateSessionWrites[sessionIdentity], indeterminate)
        XCTAssertNil(appState.anchoredSessionFileBinding(for: session))
        XCTAssertNil(appState.unanchoredManagedSessionOwnershipProofs[sessionIdentity])
        let stateURL = try XCTUnwrap(appState.sessionStateURL(for: session))
        XCTAssertEqual(stateURL.standardizedFileURL, destinationURL)
        XCTAssertFalse(appState.canSave)
        return QuarantinedSaveCopy(
            appState: appState,
            session: session,
            destinationURL: destinationURL,
            stateURL: stateURL,
            indeterminate: indeterminate,
            writerEntries: { writerEntries }
        )
    }

    /// Canonical temporary directory: the anchored writer refuses symlinked path components.
    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuarantinedSaveCopySaveTests")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return try WorkspaceFileSystemRootAuthority(rootURL: url).canonicalRootURL
    }
}
