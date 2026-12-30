import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct UnanchoredManagedSessionFileProof: Equatable {
    let location: FSLocation, identity: WSFileID, sha256Digest: String, installedWorkspaceLocation: FSLocation?
}

enum UnanchoredManagedSessionOwnershipProof: Equatable {
    case untitled, proven(UnanchoredManagedSessionFileProof), unavailable(fileURL: URL?)
}

struct ObservedRetainedFileVersion: Equatable {
    let location: FSLocation, file: MarkdownFile, identity: WSFileID, sha256Digest: String
    let preparedImageAssetAuthority: PrepImgAuth?

    init(location: FSLocation, result: MarkdownFileReadResult, preparedImageAssetAuthority: PrepImgAuth? = nil) {
        self.location = location; file = result.file; identity = result.metadata.identity
        sha256Digest = result.sha256Digest; self.preparedImageAssetAuthority = preparedImageAssetAuthority
    }

    init(
        location: FSLocation, file: MarkdownFile, identity: WSFileID,
        sha256Digest: String, preparedImageAssetAuthority: PrepImgAuth? = nil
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
    let lifecycleGeneration: UInt64, sourceSnapshot: EditorSrcSnap, diskEventGeneration: UInt64
    let intent: DeferredExternalChangeResolution, task: Task<Void, Never>
}

struct ExternalDiskInspectionTask {
    let token: UUID, session: DocumentSession, canonicalURL: URL, location: FSLocation
    let lifecycleGeneration: UInt64, diskEventGeneration: UInt64, sourceSnapshot: EditorSrcSnap
    let task: Task<Void, Never>; var transientRetry = 0
}

struct CleanDetachedSessionRecord: Equatable { let stateURL: URL, revision: Int }

struct PendingExternalReloadApplication {
    let token: UUID, generation: UInt64, session: DocumentSession, canonicalURL: URL
    let payload: ExternalReloadApplicationPayload, preparedImageAssetAuthority: PrepImgAuth?
    let acceptedSourceSnapshot: EditorSrcSnap, intent: DeferredExternalChangeResolution
    var synchronizedInstallations: Set<EditorBindInst>
}

struct ExternalReloadApplicationPayload {
    let snapshot: WorkspaceCoherentFileSnapshot, contentHash: String, textTransition: DocumentSessionTextTransition
}

struct PreparedExternalFileRead: @unchecked Sendable {
    let outcome: WorkspaceCoherentFileReadOutcome, payload: ExternalReloadApplicationPayload?
    let imageAssetAuthority: PrepImgAuth?
}

struct ExternalDiskInspectionReadContext {
    let canonicalURL: URL, location: FSLocation, token: UUID
    let lifecycleGeneration: UInt64, diskEventGeneration: UInt64; var transientRetry = 0
}

func prepareExternalFileRead(
    at location: FSLocation, reader: any WorkspaceCoherentFileReading,
    applicationPreparer: any ExternalReloadApplicationPreparing, sourceSnapshot: EditorSrcSnap
) async -> PreparedExternalFileRead {
    let fail: (WorkspaceCoherentFileReadOutcome, PrepImgAuth?) -> PreparedExternalFileRead = {
        .init(outcome: $0, payload: nil, imageAssetAuthority: $1)
    }
    guard !Task.isCancelled else { return fail(.cancelled, nil) }
    let authority: PrepImgAuth
    do {
        authority = try await cancellableDetachedOp { try prepareEditorImageAssetDocumentAuthority(at: location) }
    } catch {
        if Task.isCancelled || error is CancellationError { return fail(.cancelled, nil) }
        let read = await reader.readCoherentFile(at: location)
        guard !Task.isCancelled else { return fail(.cancelled, nil) }
        return fail({ if case .loaded = read { return .namespaceChanged }; return read }(), nil)
    }
    guard !Task.isCancelled else { return fail(.cancelled, authority) }
    let read = await reader.readCoherentFile(at: location)
    guard !Task.isCancelled else { return fail(.cancelled, authority) }
    guard case let .loaded(snapshot) = read else { return fail(read, authority) }
    do {
        try await cancellableDetachedOp {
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

func cancellableDetachedOp<Value: Sendable>(
    priority: TaskPriority = .utility, _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    try Task.checkCancellation()
    let task = Task.detached(priority: priority) {
        try Task.checkCancellation(); let value = try operation(); try Task.checkCancellation(); return value
    }
    return try await withTaskCancellationHandler {
        let value = try await task.value; try Task.checkCancellation(); return value
    } onCancel: { task.cancel() }
}

struct PreparedAnchoredFileSessionActivation {
    enum Source { case cached, retired(canonicalURL: URL), loaded }
    let canonicalURL: URL, file: MarkdownFile, binding: AnchoredWorkspaceSessionFileBinding
    let session: DocumentSession, source: Source, preparedImageAssetAuthority: PrepImgAuth?
}

struct PreparedWorkspaceReloadFile {
    let location: FSLocation, file: MarkdownFile, metadata: WorkspaceCoherentFileMetadata, sha256Digest: String
    let preparedImageAssetAuthority: PrepImgAuth?
}

struct AnchoredWorkspaceSessionFileBinding: Equatable {
    let location: FSLocation, identity: WSFileID, sha256Digest: String
}

struct IndeterminateSessionWriteContext: Equatable { let location: FSLocation, preparedSHA256Digest: String }

@MainActor extension AppState {
    func prepareAnchoredFileSessionActivation(
        file: MarkdownFile, at location: FSLocation, metadata: WorkspaceCoherentFileMetadata, sha256Digest: String,
        preparedImageAssetAuthority: PrepImgAuth? = nil, excludingRecoveryID: UUID? = nil
    ) throws -> PreparedAnchoredFileSessionActivation {
        let key = location.fileURL
        guard file.url == key, !hasStatefulRetainedAuthorityCollision(
            at: key, candidateLocation: location, excludingRecoveryID: excludingRecoveryID
        ) else { throw AppStateError.invalidSessionIdentity(key) }
        let binding = AnchoredWorkspaceSessionFileBinding(location: location, identity: metadata.identity,
                                                          sha256Digest: sha256Digest)
        let (session, source): (DocumentSession, PreparedAnchoredFileSessionActivation.Source)
        if let cached = registry.warmSession(at: key) {
            guard sessionStateURL(for: cached)?.matchesPath(key) == true else {
                throw AppStateError.invalidSessionIdentity(key)
            }
            try validateReusableAnchoredSession(cached, at: location); (session, source) = (cached, .cached)
        } else if let matches = Optional(registry.table.urls.compactMap { url, rec
                -> (URL, RetiredEditorDocumentSession)? in
            rec.retiredSession.flatMap { sessionStateURL(for: $0.session)?.matchesPath(key) == true ? (url, $0) : nil }
        }), matches.count == 1 {
            try validateReusableAnchoredSession(matches[0].1.session, at: location)
            (session, source) = (matches[0].1.session, .retired(canonicalURL: matches[0].0))
        } else {
            session = DocumentSession(opening: file.text, url: file.url, fileKind: file.fileKind); source = .loaded
        }
        return .init(canonicalURL: key, file: file, binding: binding, session: session, source: source,
                     preparedImageAssetAuthority: preparedImageAssetAuthority)
    }

    private func validateReusableAnchoredSession(_ session: DocumentSession, at location: FSLocation) throws {
        let rec = registry[session]
        guard !rec.hasIndeterminateMutation,
              rec.anchoredFileBinding.map({ $0.location == location }) ?? true,
              rec.indeterminateWriteContext.map({ $0.location == location }) ?? true
        else { throw AppStateError.invalidSessionIdentity(location.fileURL) }
    }

    func commitAnchoredFileSessionActivation(_ activation: PreparedAnchoredFileSessionActivation) {
        let (key, session) = (activation.canonicalURL, activation.session)
        switch activation.source {
        case .cached: _ = installAnchoredFileSession(session, activation: activation, mode: .cached)
        case let .retired(canonicalURL):
            guard let ret = registry[canonicalURL].retiredSession, ret.session === session else {
                assertionFailure("Prepared retired reload activation changed before commit"); return
            }
            let id = ObjectIdentifier(session), shouldRestart = registry[id].externalDiskInspectionTask != nil
            _ = advanceSessionLifecycle(for: session)
            guard installAnchoredFileSession(session, activation: activation, mode: .retired) else {
                if shouldRestart { registry.cancelExternalDiskInspectionTask(for: id) }; return
            }
            if shouldRestart || registry[key].deferredExternalResolution != nil {
                handleExternalChange(for: session, advancingDiskEvent: false)
            }
            finishRetiredEditorDocumentSessionIfPossible(for: session)
        case .loaded: _ = installAnchoredFileSession(session, activation: activation, mode: .loaded)
        }
    }

    func activateAnchoredFileSession(at location: FSLocation, expecting expectedIdentity: WSFileID? = nil) throws {
        let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location,
                                                           expecting: expectedIdentity)
        let res = read.result
        try commitAnchoredFileSessionActivation(prepareAnchoredFileSessionActivation(
            file: res.file, at: location, metadata: res.metadata,
            sha256Digest: res.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
        ))
    }

    func proveSelectedRootStillNamesCapture(selectedRoot: URL, rootAuthority: FSRootAuthority) async throws {
        try await cancellableDetachedOp {
            try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: selectedRoot)
        }
    }

    private enum AnchoredInstallMode { case cached, retired, loaded }

    @discardableResult private func installAnchoredFileSession(
        _ session: DocumentSession, activation: PreparedAnchoredFileSessionActivation, mode: AnchoredInstallMode
    ) -> Bool {
        let key = activation.canonicalURL
        if mode != .cached {
            if shownSession !== session { moveCurrentAutosaveToBackground(for: shownSession) }
            registry.setWarmSession(session, at: key)
            if mode == .loaded {
                registry.setDetached(false, for: key)
                if windowState.missingFilePrompt?.fileURL
                    .matchesPath(key) == true { windowState.missingFilePrompt = nil }
                registry[key].lastKnownDiskHash = Self.contentHash(activation.file.text)
                registry[key].lastKnownDiskModificationDate = nil
            }
        }
        if session !== shownSession { setCurrentDocument(session, synchronizingWorkspaceTree: false) }
        if mode != .loaded {
            let obs = ObservedRetainedFileVersion(
                location: activation.binding.location, file: activation.file,
                identity: activation.binding.identity, sha256Digest: activation.binding.sha256Digest,
                preparedImageAssetAuthority: activation.preparedImageAssetAuthority
            )
            guard reconcileObservedRetainedFileVersion(obs, for: session, canonicalURL: key) else {
                handleSessionAccess(url: key, isDirty: session.isDirty); return false
            }
            if mode == .retired {
                registry.setDetached(false, for: key)
                if windowState.missingFilePrompt?.fileURL
                    .matchesPath(key) == true { windowState.missingFilePrompt = nil }
            }
        }
        adoptAnchoredFileBinding(activation.binding, for: session,
                                 preparedImageAssetAuthority: activation.preparedImageAssetAuthority)
        handleSessionAccess(url: key, isDirty: session.isDirty); return true
    }

    func anchoredSessionFileBinding(for session: DocumentSession) -> AnchoredWorkspaceSessionFileBinding? {
        registry[session].anchoredFileBinding
    }

    func retainedAnchoredSessionLocation(for session: DocumentSession) -> FSLocation? {
        let rec = registry[session]
        return (rec.indeterminateWrite != nil ? rec.indeterminateWriteContext?.location : nil)
            ?? rec.anchoredFileBinding?.location
    }

    func sessionStateURL(for session: DocumentSession) -> URL? {
        if let loc = retainedAnchoredSessionLocation(for: session) { return loc.fileURL }
        switch registry[session].unanchoredOwnershipProof {
        case .untitled: return nil
        case let .proven(proof): return proof.location.fileURL
        case let .unavailable(fileURL): return fileURL
        case nil: return session.fileURL
        }
    }

    func recordKnownSessionDiskText(_ text: String, for session: DocumentSession, canonicalURL: URL) {
        if anchoredSessionFileBinding(for: session) != nil {
            registry[canonicalURL].lastKnownDiskHash = Self.contentHash(text)
            registry[canonicalURL].lastKnownDiskModificationDate = nil
        } else { recordKnownDiskText(text, for: canonicalURL) }
    }
}
