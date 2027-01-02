import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct UnanchoredManagedSessionFileProof: Equatable {
    let location: WorkspaceFileSystemLocation
    let identity: WorkspaceFileSystemIdentity
    let sha256Digest: String
    let installedWorkspaceLocation: WorkspaceFileSystemLocation?

    var retainedLocations: [WorkspaceFileSystemLocation] {
        if let installed = installedWorkspaceLocation, installed != location { return [location, installed] }
        return [location]
    }
}

enum UnanchoredManagedSessionOwnershipProof: Equatable {
    case untitled
    case proven(UnanchoredManagedSessionFileProof)
    case unavailable(fileURL: URL?)
}

/// One coherent descriptor-bound disk version observed through a session's retained authority.
/// The text, identity, and digest are inseparable: Reload/Keep Mine must never restore one
/// observation while adopting the proof of another later read.
struct ObservedRetainedFileVersion: Equatable {
    let location: WorkspaceFileSystemLocation
    let file: MarkdownFile
    let identity: WorkspaceFileSystemIdentity
    let sha256Digest: String
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?

    init(
        location: WorkspaceFileSystemLocation, result: MarkdownFileReadResult,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil
    ) {
        self.init(
            location: location, file: result.file, identity: result.metadata.identity,
            sha256Digest: result.sha256Digest, preparedImageAssetAuthority: preparedImageAssetAuthority
        )
    }

    init(
        location: WorkspaceFileSystemLocation, file: MarkdownFile, identity: WorkspaceFileSystemIdentity,
        sha256Digest: String, preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil
    ) {
        self.location = location
        self.file = file
        self.identity = identity
        self.sha256Digest = sha256Digest
        self.preparedImageAssetAuthority = preparedImageAssetAuthority
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.location == rhs.location && ExactSourceText.matches(lhs.file.text, rhs.file.text)
            && lhs.file.fileKind == rhs.file.fileKind && lhs.identity == rhs.identity
            && lhs.sha256Digest == rhs.sha256Digest
            && lhs.preparedImageAssetAuthority?.location == rhs.preparedImageAssetAuthority?.location
            && lhs.preparedImageAssetAuthority?.identity == rhs.preparedImageAssetAuthority?.identity
    }
}

struct ExternalReloadTask {
    let token: UUID
    let generation: UInt64
    let session: DocumentSession
    let canonicalURL: URL
    let location: WorkspaceFileSystemLocation
    let lifecycleGeneration: UInt64
    let sourceSnapshot: EditorDocumentSourceSnapshot
    let diskEventGeneration: UInt64
    let intent: DeferredExternalChangeResolution
    let task: Task<Void, Never>
}

struct ExternalDiskInspectionTask {
    let token: UUID
    let session: DocumentSession
    let canonicalURL: URL
    let location: WorkspaceFileSystemLocation
    let lifecycleGeneration: UInt64
    let diskEventGeneration: UInt64
    let sourceSnapshot: EditorDocumentSourceSnapshot
    let task: Task<Void, Never>
    /// How many transient read outcomes this inspection already looked past (M2).
    var transientRetry = 0
}

/// Where and at which revision a clean session was detached (M2).
struct CleanDetachedSessionRecord: Equatable {
    let stateURL: URL
    let revision: Int
}

struct PendingExternalReloadApplication {
    let token: UUID
    let generation: UInt64
    let session: DocumentSession
    let canonicalURL: URL
    let payload: ExternalReloadApplicationPayload
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
    let acceptedSourceSnapshot: EditorDocumentSourceSnapshot
    let intent: DeferredExternalChangeResolution
    var synchronizedInstallations: Set<EditorDocumentBindingInstallation>
}

struct ExternalReloadApplicationPayload {
    let snapshot: WorkspaceCoherentFileSnapshot
    let contentHash: String
    let textTransition: DocumentSessionTextTransition

    nonisolated static func preparingIfNotCancelled(
        snapshot: WorkspaceCoherentFileSnapshot, sourceSnapshot: EditorDocumentSourceSnapshot
    ) -> Self? {
        guard !Task.isCancelled else { return nil }
        let transition = DocumentSessionTextTransition(
            sourceText: sourceSnapshot.source, sourceRevision: sourceSnapshot.revision, destinationText: snapshot.text
        )
        guard !Task.isCancelled else { return nil }
        return Self(snapshot: snapshot, contentHash: snapshot.sha256Digest, textTransition: transition)
    }
}

struct PreparedExternalFileRead: @unchecked Sendable {
    let outcome: WorkspaceCoherentFileReadOutcome
    let payload: ExternalReloadApplicationPayload?
    let imageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
}

struct ExternalDiskInspectionReadContext {
    let canonicalURL: URL
    let location: WorkspaceFileSystemLocation
    let token: UUID
    let lifecycleGeneration: UInt64
    let diskEventGeneration: UInt64
    var transientRetry = 0
}

// swiftlint:disable:next cyclomatic_complexity function_body_length
func prepareExternalFileRead(
    at location: WorkspaceFileSystemLocation,
    reader: any WorkspaceCoherentFileReading,
    applicationPreparer: any ExternalReloadApplicationPreparing,
    sourceSnapshot: EditorDocumentSourceSnapshot
) async -> PreparedExternalFileRead {
    guard !Task.isCancelled else { return PreparedExternalFileRead(
        outcome: .cancelled,
        payload: nil,
        imageAssetAuthority: nil
    ) }
    let authority: PreparedEditorImageAssetDocumentAuthority
    do {
        authority = try await cancellableDetachedExternalOp {
            try prepareEditorImageAssetDocumentAuthority(at: location)
        }
    } catch {
        if Task.isCancelled || error is CancellationError {
            return PreparedExternalFileRead(outcome: .cancelled, payload: nil, imageAssetAuthority: nil)
        }
        let readOutcome = await reader.readCoherentFile(at: location)
        guard !Task.isCancelled else { return PreparedExternalFileRead(
            outcome: .cancelled,
            payload: nil,
            imageAssetAuthority: nil
        ) }
        let outcome: WorkspaceCoherentFileReadOutcome = if case .loaded = readOutcome {
            .namespaceChanged
        } else {
            readOutcome
        }
        return PreparedExternalFileRead(outcome: outcome, payload: nil, imageAssetAuthority: nil)
    }
    guard !Task.isCancelled else { return PreparedExternalFileRead(
        outcome: .cancelled,
        payload: nil,
        imageAssetAuthority: authority
    ) }
    let readOutcome = await reader.readCoherentFile(at: location)
    guard !Task.isCancelled else { return PreparedExternalFileRead(
        outcome: .cancelled,
        payload: nil,
        imageAssetAuthority: authority
    ) }

    switch readOutcome {
    case let .loaded(snapshot):
        let isValid: Bool
        do {
            isValid = try await cancellableDetachedExternalOp {
                try SecurityScopedAccess.withAccess(to: authority.location.securityScopedURL) {
                    try authority.validateLoadedIdentityAndNamespace(snapshot.metadata.identity)
                }
                return true
            }
        } catch {
            if Task.isCancelled || error is CancellationError {
                return PreparedExternalFileRead(outcome: .cancelled, payload: nil, imageAssetAuthority: authority)
            }
            isValid = false
        }
        guard isValid else { return PreparedExternalFileRead(
            outcome: .namespaceChanged,
            payload: nil,
            imageAssetAuthority: authority
        ) }
        guard !Task.isCancelled else { return PreparedExternalFileRead(
            outcome: .cancelled,
            payload: nil,
            imageAssetAuthority: authority
        ) }
        let payload = await applicationPreparer.prepare(snapshot: snapshot, sourceSnapshot: sourceSnapshot)
        guard !Task.isCancelled else { return PreparedExternalFileRead(
            outcome: .cancelled,
            payload: nil,
            imageAssetAuthority: authority
        ) }
        return PreparedExternalFileRead(outcome: readOutcome, payload: payload, imageAssetAuthority: authority)
    case .missing, .symbolicLink, .notRegularFile, .unreadable, .invalidUTF8, .namespaceChanged, .unstable, .cancelled:
        return PreparedExternalFileRead(outcome: readOutcome, payload: nil, imageAssetAuthority: authority)
    }
}

private func cancellableDetachedExternalOp<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    let task = Task.detached(priority: .utility) {
        try Task.checkCancellation()
        let value = try operation()
        try Task.checkCancellation()
        return value
    }
    return try await withTaskCancellationHandler {
        let value = try await task.value
        try Task.checkCancellation()
        return value
    } onCancel: { task.cancel() }
}
