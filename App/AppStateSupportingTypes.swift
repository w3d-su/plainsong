import EditorKit
import Foundation
import MarkdownCore
import PreviewKit
import WorkspaceKit

typealias WSFileID = WorkspaceFileSystemIdentity
typealias WSFSError = WorkspaceAnchoredFileSystemError
typealias PrepImgAuth = PreparedEditorImageAssetDocumentAuthority
typealias ExportProduct = ExportCommandProduct
typealias ExportSnap = ExportHTMLOperationSnapshot
typealias ExportRes = ExportHTMLOperationResult
typealias ExportStop = ExportHTMLStopReason
typealias EditorBindID = EditorDocumentBindingID
typealias EditorBindInst = EditorDocumentBindingInstallation
typealias EditorSrcSnap = EditorDocumentSourceSnapshot
typealias EditorDocID = EditorDocumentIdentity

protocol LastOpenedFilePersisting: AnyObject { func save(_ url: URL) throws; func restore() throws -> URL? }
extension LastOpenedFileStore: LastOpenedFilePersisting {}
protocol RecentItemPersisting: AnyObject { func save(_ url: URL) throws; func restore() throws -> [URL] }
extension RecentItemStore: RecentItemPersisting {}

protocol WorkspaceDirectoryScanning: Sendable {
    func snapshotCapture(root: URL) async throws -> WorkspaceDirectorySnapshotCapture
    func snapshotCapture(root: URL, pruning: WorkspaceScanPruning) async throws -> WorkspaceDirectorySnapshotCapture
}

extension WorkspaceDirectoryScanning {
    func snapshotCapture(root: URL, pruning _: WorkspaceScanPruning) async throws -> WorkspaceDirectorySnapshotCapture {
        try await snapshotCapture(root: root)
    }
}

extension WorkspaceDirectoryScanner: WorkspaceDirectoryScanning {}
enum WorkspaceSelectionFocus { @TaskLocal static var requestsEditorFocus = true }

@MainActor enum UnwiredContainerHook {
    static var reportOverrideForTesting: (@MainActor (StaticString, StaticString, UInt) -> Void)?
    static func report(_ hook: StaticString, fileID: StaticString, line: UInt) {
        if let ov = reportOverrideForTesting { ov(hook, fileID, line); return }
        assertionFailure("\(hook) was called before AppState connected it, from \(fileID):\(line)")
    }
}

protocol ExternalReloadApplicationPreparing: Sendable {
    func prepare(
        snapshot: WorkspaceCoherentFileSnapshot, sourceSnapshot: EditorSrcSnap
    ) async -> ExternalReloadApplicationPayload?
}

// swiftlint:disable:next type_name
struct ProductionExternalReloadApplicationPreparer: ExternalReloadApplicationPreparing {
    var willPrepare: (@Sendable () -> Void)?, didPrepare: (@Sendable () -> Void)?

    func prepare(
        snapshot: WorkspaceCoherentFileSnapshot, sourceSnapshot: EditorSrcSnap
    ) async -> ExternalReloadApplicationPayload? {
        let task = Task<ExternalReloadApplicationPayload?, Never>.detached(priority: .utility) {
            guard !Task.isCancelled else { return nil }; willPrepare?()
            guard !Task.isCancelled, let payload = ExternalReloadApplicationPayload.preparingIfNotCancelled(
                snapshot: snapshot, sourceSnapshot: sourceSnapshot
            ), !Task.isCancelled else { return nil }
            didPrepare?(); return payload
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

struct FileWriteArtifactNotice: Identifiable, Equatable {
    var id = UUID()
    let destinationURL: URL, destinationWasCommitted: Bool, artifactState: WorkspaceFileWriteArtifactState

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.destinationURL == rhs.destinationURL && lhs.destinationWasCommitted == rhs.destinationWasCommitted
            && lhs.artifactState == rhs.artifactState
    }
}

// swiftlint:disable:next type_name
enum IndeterminateFileWriteReconciliationState: Equatable { case symbolicLink, notRegularFile, unreadable }
// swiftlint:disable:next type_name
struct IndeterminateFileWriteReconciliationPrompt: Equatable {
    let fileURL: URL, state: IndeterminateFileWriteReconciliationState
}

struct AppStateUserVisibleError: Identifiable {
    let id = UUID()
    let title: String, message: String
    var showWindow: (@MainActor () -> Void)?
}

struct WorkspaceTrashCleanupNotice: Identifiable, Equatable {
    let id = UUID()
    let stagingLocation: FSLocation
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stagingLocation == rhs.stagingLocation
    }
}

enum WorkspaceMutationRecoveryBannerPlacement: Equatable { case global, editor, hidden }
enum DeferredExternalChangeResolution: Equatable { case reload, keepMine }

struct RetiredEditorDocumentSession {
    let canonicalURL: URL, session: DocumentSession
    var bindingIDs: Set<EditorBindID>, awaitingInstallations: Set<EditorBindInst>
    var securityScopedAuthorityOwners: [RetiredWorkspaceAuthorityOwner]
}

struct ExternalResolutionIntentCapture: Equatable {
    let intent: DeferredExternalChangeResolution, sourceSnapshot: EditorSrcSnap
    var diskEventGeneration: UInt64
}

final class RetiredWorkspaceAuthorityOwner: @unchecked Sendable {
    let authority: SecurityScopedResourceAccess
    private let lock = NSLock()
    private var dependentSessions: Set<ObjectIdentifier> = [], isStopped = false
    init(authority: SecurityScopedResourceAccess) {
        self.authority = authority
    }

    deinit { stop() }
    var hasStopped: Bool {
        lock.withLock { isStopped }
    }

    var dependentSessionCount: Int {
        lock.withLock { dependentSessions.count }
    }

    func retain(_ ses: DocumentSession) {
        lock.withLock { if !isStopped { dependentSessions.insert(ObjectIdentifier(ses)) } }
    }

    func release(_ ses: DocumentSession) {
        stopIf { dependentSessions.remove(ObjectIdentifier(ses)); return dependentSessions.isEmpty }
    }

    func stopIfUnused() {
        stopIf { dependentSessions.isEmpty }
    }

    func stop() {
        stopIf { dependentSessions.removeAll(); return true }
    }

    private func stopIf(_ check: () -> Bool) {
        let now = lock.withLock { guard check(), !isStopped else { return false }; isStopped = true; return true }
        if now { authority.stop() }
    }
}

enum AppStateError: LocalizedError {
    case unsupportedFile(URL), missingFile(URL), unresolvedExternalChange(URL), invalidSessionIdentity(URL)
    case duplicateSessionOwnership(URL), pendingEditorSource(URL), unsafeWriteTarget(URL)
    case workspaceMutationInProgress(URL), workspaceMutationRecoveryUnavailable(URL)
    case unsavedChangesPreventTermination(URL), recoveryDestinationConflictsOriginal(URL), windowFileOpenRefused

    var errorDescription: String? {
        switch self {
        case let .unsupportedFile(url): "\(url.lastPathComponent) is not a supported Markdown file."
        case let .missingFile(url): "\(url.lastPathComponent) is no longer on disk. Save a copy or close it."
        case let .unresolvedExternalChange(url):
            "\(url.lastPathComponent) changed on disk. Choose Reload or Keep mine before saving."
        case let .invalidSessionIdentity(url):
            "The cached editor session for \(url.lastPathComponent) no longer matches that file."
        case let .duplicateSessionOwnership(url): "More than one editor session owns \(url.lastPathComponent)."
        case let .pendingEditorSource(url): "\(url.lastPathComponent) still has editor input waiting to synchronize."
        case let .unsafeWriteTarget(url):
            "\(url.lastPathComponent) no longer refers to the file owned by this editor session."
        case let .workspaceMutationInProgress(url):
            "\(url.lastPathComponent) is being moved. Wait for the workspace operation to finish."
        case let .workspaceMutationRecoveryUnavailable(url):
            "Saved recovery information for \(url.lastPathComponent) could not be loaded. "
                + "Stop tracking the unreadable recovery before reading or writing files."
        case let .unsavedChangesPreventTermination(url):
            "\(url.lastPathComponent) still has changes that are not safely saved or recovered."
        case let .recoveryDestinationConflictsOriginal(url):
            "Choose a different name or folder for the recovery copy; "
                + "\(url.lastPathComponent) may belong to another file."
        case .windowFileOpenRefused: "This window cannot open files. Use the existing window."
        }
    }
}
