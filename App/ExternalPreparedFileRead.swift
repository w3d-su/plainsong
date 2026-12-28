import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct UnanchoredManagedSessionFileProof: Equatable {
    let location: FSLocation, identity: WorkspaceFileSystemIdentity, sha256Digest: String
    let installedWorkspaceLocation: FSLocation?

    var retainedLocations: [FSLocation] {
        if let installed = installedWorkspaceLocation, installed != location { return [location, installed] }
        return [location]
    }
}

enum UnanchoredManagedSessionOwnershipProof: Equatable {
    case untitled
    case proven(UnanchoredManagedSessionFileProof)
    case unavailable(fileURL: URL?)
}

struct ObservedRetainedFileVersion: Equatable {
    let location: FSLocation, file: MarkdownFile, identity: WorkspaceFileSystemIdentity, sha256Digest: String
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?

    init(
        location: FSLocation, result: MarkdownFileReadResult,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil
    ) {
        self.init(
            location: location, file: result.file, identity: result.metadata.identity,
            sha256Digest: result.sha256Digest, preparedImageAssetAuthority: preparedImageAssetAuthority
        )
    }

    init(
        location: FSLocation, file: MarkdownFile, identity: WorkspaceFileSystemIdentity,
        sha256Digest: String, preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil
    ) {
        self.location = location; self.file = file; self.identity = identity
        self.sha256Digest = sha256Digest; self.preparedImageAssetAuthority = preparedImageAssetAuthority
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
    let token: UUID, generation: UInt64, session: DocumentSession, canonicalURL: URL, location: FSLocation
    let lifecycleGeneration: UInt64, sourceSnapshot: EditorDocumentSourceSnapshot, diskEventGeneration: UInt64
    let intent: DeferredExternalChangeResolution, task: Task<Void, Never>
}

struct ExternalDiskInspectionTask {
    let token: UUID, session: DocumentSession, canonicalURL: URL, location: FSLocation
    let lifecycleGeneration: UInt64, diskEventGeneration: UInt64, sourceSnapshot: EditorDocumentSourceSnapshot
    let task: Task<Void, Never>; var transientRetry = 0
}

struct CleanDetachedSessionRecord: Equatable { let stateURL: URL, revision: Int }

struct PendingExternalReloadApplication {
    let token: UUID, generation: UInt64, session: DocumentSession, canonicalURL: URL
    let payload: ExternalReloadApplicationPayload
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
    let acceptedSourceSnapshot: EditorDocumentSourceSnapshot, intent: DeferredExternalChangeResolution
    var synchronizedInstallations: Set<EditorDocumentBindingInstallation>
}

struct ExternalReloadApplicationPayload {
    let snapshot: WorkspaceCoherentFileSnapshot, contentHash: String, textTransition: DocumentSessionTextTransition

    nonisolated static func preparingIfNotCancelled(
        snapshot: WorkspaceCoherentFileSnapshot, sourceSnapshot: EditorDocumentSourceSnapshot
    ) -> Self? {
        guard !Task.isCancelled else { return nil }
        let transition = DocumentSessionTextTransition(
            sourceText: sourceSnapshot.source, sourceRevision: sourceSnapshot.revision, destinationText: snapshot.text
        )
        return Task.isCancelled ? nil : Self(
            snapshot: snapshot,
            contentHash: snapshot.sha256Digest,
            textTransition: transition
        )
    }
}

struct PreparedExternalFileRead: @unchecked Sendable {
    let outcome: WorkspaceCoherentFileReadOutcome, payload: ExternalReloadApplicationPayload?
    let imageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
}

struct ExternalDiskInspectionReadContext {
    let canonicalURL: URL, location: FSLocation, token: UUID
    let lifecycleGeneration: UInt64, diskEventGeneration: UInt64; var transientRetry = 0
}

func prepareExternalFileRead(
    at location: FSLocation, reader: any WorkspaceCoherentFileReading,
    applicationPreparer: any ExternalReloadApplicationPreparing, sourceSnapshot: EditorDocumentSourceSnapshot
) async -> PreparedExternalFileRead {
    func fail(_ outcome: WorkspaceCoherentFileReadOutcome, _ auth: PreparedEditorImageAssetDocumentAuthority? = nil)
        -> PreparedExternalFileRead
    {
        .init(outcome: outcome, payload: nil, imageAssetAuthority: auth)
    }
    guard !Task.isCancelled else { return fail(.cancelled) }
    let authority: PreparedEditorImageAssetDocumentAuthority
    do {
        authority = try await cancellableDetachedExternalOp {
            try prepareEditorImageAssetDocumentAuthority(at: location)
        }
    } catch {
        if Task.isCancelled || error is CancellationError { return fail(.cancelled) }
        let read = await reader.readCoherentFile(at: location)
        guard !Task.isCancelled else { return fail(.cancelled) }
        if case .loaded = read { return fail(.namespaceChanged) }
        return fail(read)
    }
    guard !Task.isCancelled else { return fail(.cancelled, authority) }
    let read = await reader.readCoherentFile(at: location)
    guard !Task.isCancelled else { return fail(.cancelled, authority) }
    guard case let .loaded(snapshot) = read else { return fail(read, authority) }
    do {
        try await cancellableDetachedExternalOp {
            try SecurityScopedAccess.withAccess(to: authority.location.securityScopedURL) {
                try authority.validateLoadedIdentityAndNamespace(snapshot.metadata.identity)
            }
        }
    } catch {
        return fail(Task.isCancelled || error is CancellationError ? .cancelled : .namespaceChanged, authority)
    }
    guard !Task.isCancelled else { return fail(.cancelled, authority) }
    let payload = await applicationPreparer.prepare(snapshot: snapshot, sourceSnapshot: sourceSnapshot)
    return Task.isCancelled
        ? fail(.cancelled, authority) : .init(outcome: read, payload: payload, imageAssetAuthority: authority)
}

private func cancellableDetachedExternalOp<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    let task = Task.detached(priority: .utility) {
        try Task.checkCancellation(); let value = try operation(); try Task.checkCancellation(); return value
    }
    return try await withTaskCancellationHandler {
        let value = try await task.value; try Task.checkCancellation(); return value
    } onCancel: { task.cancel() }
}
