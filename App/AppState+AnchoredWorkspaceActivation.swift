import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct PreparedAnchoredFileSessionActivation {
    enum Source { case cached, retired(canonicalURL: URL), loaded }
    let canonicalURL: URL, file: MarkdownFile, binding: AnchoredWorkspaceSessionFileBinding
    let session: DocumentSession, source: Source
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
}

struct PreparedWorkspaceReloadFile {
    let location: FSLocation, file: MarkdownFile, metadata: WorkspaceCoherentFileMetadata, sha256Digest: String
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
}

struct AnchoredWorkspaceSessionFileBinding: Equatable {
    let location: FSLocation, identity: WorkspaceFileSystemIdentity, sha256Digest: String
}

struct IndeterminateSessionWriteContext: Equatable { let location: FSLocation, preparedSHA256Digest: String }

@MainActor
extension AppState {
    func prepareAnchoredFileSessionActivation(
        file: MarkdownFile, at location: FSLocation, metadata: WorkspaceCoherentFileMetadata, sha256Digest: String,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil, excludingRecoveryID: UUID? = nil
    ) throws -> PreparedAnchoredFileSessionActivation {
        let key = location.fileURL
        guard file.url == key, !hasStatefulRetainedAuthorityCollision(
            at: key, candidateLocation: location, excludingRecoveryID: excludingRecoveryID
        ) else { throw AppStateError.invalidSessionIdentity(key) }
        let binding = AnchoredWorkspaceSessionFileBinding(
            location: location, identity: metadata.identity, sha256Digest: sha256Digest
        )
        let (session, source): (DocumentSession, PreparedAnchoredFileSessionActivation.Source)
        if let cached = registry.warmSession(at: key) {
            guard sessionStateURL(for: cached)?.matchesPath(key) == true else {
                throw AppStateError.invalidSessionIdentity(key)
            }
            try validateReusableAnchoredSession(cached, at: location); (session, source) = (cached, .cached)
        } else if let match = singleRetiredMatch(matchingStateURL: key) {
            try validateReusableAnchoredSession(match.1.session, at: location)
            (session, source) = (match.1.session, .retired(canonicalURL: match.0))
        } else {
            session = DocumentSession(opening: file.text, url: file.url, fileKind: file.fileKind); source = .loaded
        }
        return .init(
            canonicalURL: key, file: file, binding: binding, session: session,
            source: source, preparedImageAssetAuthority: preparedImageAssetAuthority
        )
    }

    private func singleRetiredMatch(matchingStateURL key: URL) -> (URL, RetiredEditorDocumentSession)? {
        let matches = registry.table.urls.compactMap { url, rec -> (URL, RetiredEditorDocumentSession)? in
            rec.retiredSession.flatMap { sessionStateURL(for: $0.session)?.matchesPath(key) == true ? (url, $0) : nil }
        }
        return matches.count == 1 ? matches[0] : nil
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
        case .cached:
            _ = installAnchoredFileSession(session, activation: activation, mode: .cached)
        case let .retired(canonicalURL):
            guard let ret = registry[canonicalURL].retiredSession, ret.session === session else {
                assertionFailure("Prepared retired reload activation changed before commit"); return
            }
            let id = ObjectIdentifier(session), shouldRestart = registry[id].externalDiskInspectionTask != nil
            _ = advanceSessionLifecycle(for: session)
            guard installAnchoredFileSession(session, activation: activation, mode: .retired) else {
                if shouldRestart { registry.cancelExternalDiskInspectionTask(for: id) }
                return
            }
            if shouldRestart || registry[key].deferredExternalResolution != nil {
                handleExternalChange(for: session, advancingDiskEvent: false)
            }
            finishRetiredEditorDocumentSessionIfPossible(for: session)
        case .loaded:
            _ = installAnchoredFileSession(session, activation: activation, mode: .loaded)
        }
    }

    func activateAnchoredFileSession(
        at location: FSLocation, expecting expectedIdentity: WorkspaceFileSystemIdentity? = nil
    ) throws {
        let read = try prepareEditorImageAssetDocumentRead(
            fileStore: registry.fileStore, at: location, expecting: expectedIdentity
        )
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

    func prepareAnchoredWorkspaceReloadFile(
        rootAuthority: FSRootAuthority, candidateURL: URL
    ) async throws -> PreparedWorkspaceReloadFile {
        let fileStore = registry.fileStore
        return try await cancellableDetachedOp {
            let location = try rootAuthority.canonicalizedLocation(forFileURL: candidateURL)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: location)
            return .init(
                location: location, file: read.result.file, metadata: read.result.metadata,
                sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
            )
        }
    }

    private enum AnchoredInstallMode { case cached, retired, loaded }

    @discardableResult
    private func installAnchoredFileSession(
        _ session: DocumentSession, activation: PreparedAnchoredFileSessionActivation, mode: AnchoredInstallMode
    ) -> Bool {
        let key = activation.canonicalURL
        if mode != .cached {
            if shownSession !== session { moveCurrentAutosaveToBackground(for: shownSession) }
            registry.setWarmSession(session, at: key)
            if mode == .loaded {
                clearMissingFileActivationFence(at: key)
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
            if mode == .retired { clearMissingFileActivationFence(at: key) }
        }
        adoptAnchoredFileBinding(
            activation.binding, for: session, preparedImageAssetAuthority: activation.preparedImageAssetAuthority
        )
        handleSessionAccess(url: key, isDirty: session.isDirty); return true
    }

    private func clearMissingFileActivationFence(at key: URL) {
        registry.setDetached(false, for: key)
        if windowState.missingFilePrompt?.fileURL.matchesPath(key) == true { windowState.missingFilePrompt = nil }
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
