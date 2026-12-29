@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// The registry keys file ownership by a session's `ObjectIdentifier`, which is its address.
/// An entry that outlives its session is inherited by the next session allocated there, so a
/// replaced document must take its entries with it. These tests check the entries themselves:
/// they do not depend on the allocator reusing an address.
@MainActor
final class ReplacedSessionOwnershipAppTests: XCTestCase {
    func testReplacingAStandaloneFileReleasesItsProof() throws {
        let fixture = try ReplacedSessionFixture(testCase: self)
        let appState = fixture.appState
        try appState.open(url: fixture.url("a.md"), rememberAsLastOpened: false, preserveWorkspace: false)
        weak var replaced = appState.shownSession
        let identity = ObjectIdentifier(appState.shownSession)
        guard case .proven? = appState.unanchoredManagedSessionOwnershipProofs[identity] else {
            return XCTFail("An opened standalone file starts with a proven ownership record")
        }

        try appState.open(url: fixture.url("b.md"), rememberAsLastOpened: false, preserveWorkspace: false)

        XCTAssertNil(replaced, "Nothing may keep the replaced document alive")
        XCTAssertNil(appState.unanchoredManagedSessionOwnershipProofs[identity])
        assertOwnershipNamesOnlyReferencedSessions(appState)
        XCTAssertEqual(appState.sessionStateURL(for: appState.shownSession), fixture.url("b.md"))
    }

    func testReplacingAWorkspaceFileReleasesItsBindingAndImageAuthority() throws {
        let fixture = try SecondWindowRegistryFixture.make(testCase: self)
        let appState = fixture.appState
        let identity = ObjectIdentifier(fixture.first)
        let read = try prepareEditorImageAssetDocumentRead(
            fileStore: appState.fileStore,
            at: fixture.firstLocation
        )
        appState.installEditorImageAssetDocumentAuthority(
            for: fixture.first,
            location: fixture.firstLocation,
            identity: read.result.metadata.identity,
            preparedAuthority: read.preparedAuthority,
            allowsBootstrapWithoutRetainedLineage: true
        )
        XCTAssertNotNil(appState.anchoredSessionFileBindings[identity])
        XCTAssertNotNil(appState.editorImageAssetDocumentAuthorities[identity])
        let standalone = try ReplacedSessionFixture(testCase: self)

        try appState.open(url: standalone.url("a.md"), rememberAsLastOpened: false, preserveWorkspace: false)

        XCTAssertNil(appState.anchoredSessionFileBindings[identity])
        XCTAssertNil(appState.editorImageAssetDocumentAuthorities[identity])
        XCTAssertNotNil(
            appState.anchoredSessionFileBindings[ObjectIdentifier(fixture.second)],
            "The document another window shows keeps its binding"
        )
    }

    func testReplacedFileKeepsItsProofUntilItsEditorIsGone() throws {
        let fixture = try ReplacedSessionFixture(testCase: self)
        let appState = fixture.appState
        try appState.open(url: fixture.url("a.md"), rememberAsLastOpened: false, preserveWorkspace: false)
        let replaced = appState.shownSession
        let identity = ObjectIdentifier(replaced)
        let proof = try XCTUnwrap(appState.unanchoredManagedSessionOwnershipProofs[identity])
        let binding = appState.editorDocumentBinding(for: replaced)
        let installation = EditorDocumentBindingInstallation(
            bindingID: binding.id,
            installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(installation))

        try appState.open(url: fixture.url("b.md"), rememberAsLastOpened: false, preserveWorkspace: false)

        XCTAssertTrue(appState.isRetiredEditorSession(replaced))
        XCTAssertEqual(appState.unanchoredManagedSessionOwnershipProofs[identity], proof)

        binding.onLifecycle(.revoked(installation))

        XCTAssertFalse(appState.isRetiredEditorSession(replaced))
        XCTAssertNil(appState.unanchoredManagedSessionOwnershipProofs[identity])
        assertOwnershipNamesOnlyReferencedSessions(appState)
    }

    /// Nothing looks at a replaced document again once its last disk read ends, so the end of
    /// the read releases what the read kept.
    func testADiskInspectionKeepsAReplacedFilesProofUntilItEnds() async throws {
        let reader = HeldCoherentFileReader()
        let fixture = try ReplacedSessionFixture(testCase: self, coherentFileReader: reader)
        let appState = fixture.appState
        try appState.open(url: fixture.url("a.md"), rememberAsLastOpened: false, preserveWorkspace: false)
        let identity = ObjectIdentifier(appState.shownSession)
        appState.handleExternalChange(for: appState.shownSession)
        try await reader.waitForRead(1)

        try appState.open(url: fixture.url("b.md"), rememberAsLastOpened: false, preserveWorkspace: false)
        XCTAssertNotNil(appState.externalDiskInspectionTasks[identity])
        XCTAssertNotNil(appState.unanchoredManagedSessionOwnershipProofs[identity])

        let inspection = try XCTUnwrap(appState.externalDiskInspectionTasks[identity]?.task)
        reader.release()
        await inspection.value

        XCTAssertNil(appState.externalDiskInspectionTasks[identity])
        XCTAssertNil(appState.unanchoredManagedSessionOwnershipProofs[identity])
        assertOwnershipNamesOnlyReferencedSessions(appState)
    }

    /// The same for Reload. Undoing the last edit leaves a clean document whose conflict still
    /// offers Reload, and a clean document can be replaced while that read runs.
    func testAReloadKeepsAReplacedFilesProofUntilItEnds() async throws {
        let reader = HeldCoherentFileReader()
        let fixture = try ReplacedSessionFixture(testCase: self, coherentFileReader: reader)
        let appState = fixture.appState
        let url = fixture.url("a.md")
        try appState.open(url: url, rememberAsLastOpened: false, preserveWorkspace: false)
        let identity = ObjectIdentifier(appState.shownSession)
        appState.pendingExternalTexts[url] = "changed on disk"
        appState.externalChangePrompt = AppState.ExternalChangePrompt(fileURL: url)
        appState.reloadExternallyChangedFile()
        try await reader.waitForRead(1)

        try appState.open(url: fixture.url("b.md"), rememberAsLastOpened: false, preserveWorkspace: false)
        XCTAssertNotNil(appState.externalReloadTasks[identity])
        XCTAssertNotNil(appState.unanchoredManagedSessionOwnershipProofs[identity])

        let reload = try XCTUnwrap(appState.externalReloadTasks[identity]?.task)
        reader.release()
        await reload.value

        XCTAssertNil(appState.externalReloadTasks[identity], "A replaced document must not be read again")
        XCTAssertNil(appState.unanchoredManagedSessionOwnershipProofs[identity])
        assertOwnershipNamesOnlyReferencedSessions(appState)
    }

    /// Fails closed: each remaining holder keeps both kinds of record, and releasing the last
    /// one lets them go.
    func testEveryRemainingHolderKeepsAFileBackedSessionsOwnership() throws {
        let fixture = try SecondWindowRegistryFixture.make(testCase: self)
        let appState = fixture.appState
        fixture.hideSecond()
        let session = fixture.second
        let identity = ObjectIdentifier(session)
        let binding = try XCTUnwrap(appState.anchoredSessionFileBindings[identity])
        let proof = UnanchoredManagedSessionOwnershipProof.proven(UnanchoredManagedSessionFileProof(
            location: fixture.secondLocation,
            identity: fixture.secondIdentity,
            sha256Digest: binding.sha256Digest,
            installedWorkspaceLocation: nil
        ))

        for holder in OwnershipHolder.allCases {
            for isAnchored in [true, false] {
                appState.anchoredSessionFileBindings[identity] = isAnchored ? binding : nil
                appState.unanchoredManagedSessionOwnershipProofs[identity] = isAnchored ? nil : proof
                let release = holder.hold(session, fixture: fixture)

                appState.releaseUnreferencedSessionOwnership(for: session)

                XCTAssertEqual(
                    appState.retainedManagedSessionLocation(for: session),
                    fixture.secondLocation,
                    "\(holder) must keep the \(isAnchored ? "binding" : "proof")"
                )

                release()
                appState.releaseUnreferencedSessionOwnership(for: session)

                XCTAssertNil(appState.anchoredSessionFileBindings[identity], "\(holder)")
                XCTAssertNil(appState.unanchoredManagedSessionOwnershipProofs[identity], "\(holder)")
            }
        }
    }

    private func assertOwnershipNamesOnlyReferencedSessions(
        _ appState: AppState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let referenced = Set(appState.registry.sessions(from: [
            .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
        ]).map(ObjectIdentifier.init))
        let recorded: [(String, Set<ObjectIdentifier>)] = [
            ("proofs", Set(appState.unanchoredManagedSessionOwnershipProofs.keys)),
            ("bindings", Set(appState.anchoredSessionFileBindings.keys)),
            ("image authorities", Set(appState.editorImageAssetDocumentAuthorities.keys)),
            ("indeterminate writes", Set(appState.indeterminateSessionWrites.keys)),
            ("indeterminate contexts", Set(appState.indeterminateSessionWriteContexts.keys)),
        ]
        for (name, identities) in recorded {
            XCTAssertTrue(
                identities.isSubset(of: referenced),
                "\(name) name a session nothing references",
                file: file,
                line: line
            )
        }
    }
}

/// What may still hold a session after its window moved on.
@MainActor
private enum OwnershipHolder: CaseIterable {
    case window, warmCache, editorRegistration, editorInstallation, pendingEditorSource, retirement
    case textRecovery, operationRecovery, diskInspection, externalReload
    case indeterminateWrite, indeterminateContext, quarantine, writeFence

    /// Installs the holder and returns the closure that removes it.
    func hold(_ session: DocumentSession, fixture: SecondWindowRegistryFixture) -> () -> Void {
        let appState = fixture.appState
        let identity = ObjectIdentifier(session)
        let installation = EditorDocumentBindingInstallation(
            bindingID: EditorDocumentBindingID(),
            installationID: EditorDocumentBindingInstallationID()
        )
        let snapshot = EditorDocumentSourceSnapshot(source: session.text, revision: session.version)
        switch self {
        case .window:
            fixture.secondWindow.shownSession = session
            return { fixture.hideSecond() }
        case .warmCache:
            appState.registry.setWarmSession(session, at: fixture.secondURL)
            return { appState.registry.setWarmSession(nil, at: fixture.secondURL) }
        case .editorRegistration:
            appState.editorDocumentBindingSessions[installation.bindingID] = session
            return { appState.editorDocumentBindingSessions[installation.bindingID] = nil }
        case .editorInstallation:
            appState.editorBindingInstallations[installation] = session
            return { appState.editorBindingInstallations[installation] = nil }
        case .pendingEditorSource:
            appState.pendingEditorSourceInstallations[installation] = session
            return { appState.pendingEditorSourceInstallations[installation] = nil }
        case .retirement:
            appState.retiredEditorDocumentSessions[fixture.secondURL] = RetiredEditorDocumentSession(
                canonicalURL: fixture.secondURL,
                session: session,
                bindingIDs: [installation.bindingID],
                awaitingInstallations: [installation],
                securityScopedAuthorityOwners: []
            )
            return { appState.retiredEditorDocumentSessions[fixture.secondURL] = nil }
        case .textRecovery:
            let id = UUID()
            appState.workspaceMutationTextRecoverySessions[id] = session
            return { appState.workspaceMutationTextRecoverySessions[id] = nil }
        case .operationRecovery:
            appState.workspaceMutationRecoveryIDBySession[identity] = UUID()
            return { appState.workspaceMutationRecoveryIDBySession[identity] = nil }
        case .diskInspection:
            appState.externalDiskInspectionTasks[identity] = ExternalDiskInspectionTask(
                token: UUID(),
                session: session,
                canonicalURL: fixture.secondURL,
                location: fixture.secondLocation,
                lifecycleGeneration: 0,
                diskEventGeneration: 0,
                sourceSnapshot: snapshot,
                task: Task {}
            )
            return { appState.externalDiskInspectionTasks[identity] = nil }
        case .externalReload:
            appState.externalReloadTasks[identity] = ExternalReloadTask(
                token: UUID(),
                generation: 0,
                session: session,
                canonicalURL: fixture.secondURL,
                location: fixture.secondLocation,
                lifecycleGeneration: 0,
                sourceSnapshot: snapshot,
                diskEventGeneration: 0,
                intent: .reload,
                task: Task {}
            )
            return { appState.externalReloadTasks[identity] = nil }
        case .indeterminateWrite:
            appState.indeterminateSessionWrites[identity] = WorkspaceIndeterminateFileWrite(
                reason: .durabilityFailed,
                preparedMetadata: nil,
                recoveryArtifact: .none
            )
            return { appState.indeterminateSessionWrites[identity] = nil }
        case .indeterminateContext:
            appState.indeterminateSessionWriteContexts[identity] = IndeterminateSessionWriteContext(
                location: fixture.secondLocation,
                preparedSHA256Digest: "digest"
            )
            return { appState.indeterminateSessionWriteContexts[identity] = nil }
        case .quarantine:
            appState.indeterminateWorkspaceMutationSessions.insert(identity)
            return { _ = appState.indeterminateWorkspaceMutationSessions.remove(identity) }
        case .writeFence:
            appState.workspaceMutationWriteFences.insert(identity)
            return { _ = appState.workspaceMutationWriteFences.remove(identity) }
        }
    }
}

@MainActor
private final class ReplacedSessionFixture {
    let appState: AppState
    private let root: URL

    init(
        testCase: XCTestCase,
        coherentFileReader: any WorkspaceCoherentFileReading = WorkspaceCoherentFileReader()
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReplacedSessionOwnershipAppTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = try WorkspaceFileSystemRootAuthority(rootURL: directory).canonicalRootURL
        let suiteName = "ReplacedSessionOwnershipAppTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        for name in ["a", "b"] {
            try Data("\(name) on disk".utf8).write(to: root.appendingPathComponent("\(name).md"))
        }
        appState = AppState(
            coherentFileReader: coherentFileReader,
            workspaceMutationOperationRecoveryStore: TransientMutationOperationStore(),
            workspaceMutationTextRecoveryStore: TransientMutationTextStore(),
            shouldRestoreLastOpenedFile: false,
            userDefaults: defaults
        )
        testCase.addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
    }

    func url(_ name: String) -> URL {
        root.appendingPathComponent(name)
    }
}

/// Holds every read until `release()`, then reads the disk. Later reads run at once.
private final class HeldCoherentFileReader: WorkspaceCoherentFileReading, @unchecked Sendable {
    private let lock = NSLock()
    private let base = WorkspaceCoherentFileReader()
    private var isReleased = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var reads = 0

    var readCount: Int {
        lock.withLock { reads }
    }

    func waitForRead(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(5)
        while readCount < count {
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func release() {
        let released = lock.withLock {
            isReleased = true
            defer { waiting = [] }
            return waiting
        }
        for continuation in released {
            continuation.resume()
        }
    }

    func readCoherentFile(at url: URL) async -> WorkspaceCoherentFileReadOutcome {
        await hold()
        return await base.readCoherentFile(at: url)
    }

    func readCoherentFile(at location: WorkspaceFileSystemLocation) async -> WorkspaceCoherentFileReadOutcome {
        await hold()
        return await base.readCoherentFile(at: location)
    }

    private func hold() async {
        await withCheckedContinuation { continuation in
            let runsNow = lock.withLock {
                reads += 1
                if !isReleased { waiting.append(continuation) }
                return isReleased
            }
            if runsNow { continuation.resume() }
        }
    }
}
