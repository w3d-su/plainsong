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
        guard file.url == key,
              !hasStatefulRetainedAuthorityCollision(
                  at: key,
                  candidateLocation: location,
                  excludingRecoveryID: excludingRecoveryID
              )
        else { throw AppStateError.invalidSessionIdentity(key) }
        let binding = AnchoredWorkspaceSessionFileBinding(
            location: location, identity: metadata.identity, sha256Digest: sha256Digest
        )
        if let cached = registry.warmSession(at: key) {
            guard sessionStateURL(for: cached)?.matchesPath(key) == true
            else { throw AppStateError.invalidSessionIdentity(key) }
            try validateReusableAnchoredSession(cached, at: location)
            return .init(
                canonicalURL: key, file: file, binding: binding, session: cached,
                source: .cached, preparedImageAssetAuthority: preparedImageAssetAuthority
            )
        }
        let retiredMatches = registry.table.urls.compactMap { url, rec -> (URL, RetiredEditorDocumentSession)? in
            guard let ret = rec.retiredSession,
                  sessionStateURL(for: ret.session)?.matchesPath(key) == true else { return nil }
            return (url, ret)
        }
        if retiredMatches.count == 1, let match = retiredMatches.first {
            try validateReusableAnchoredSession(match.1.session, at: location)
            return .init(
                canonicalURL: key, file: file, binding: binding, session: match.1.session,
                source: .retired(canonicalURL: match.0), preparedImageAssetAuthority: preparedImageAssetAuthority
            )
        }
        return .init(
            canonicalURL: key, file: file, binding: binding,
            session: DocumentSession(opening: file.text, url: file.url, fileKind: file.fileKind),
            source: .loaded, preparedImageAssetAuthority: preparedImageAssetAuthority
        )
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
        let obs = ObservedRetainedFileVersion(
            location: activation.binding.location, file: activation.file,
            identity: activation.binding.identity, sha256Digest: activation.binding.sha256Digest,
            preparedImageAssetAuthority: activation.preparedImageAssetAuthority
        )
        switch activation.source {
        case .cached:
            if session !== shownSession { setCurrentDocument(session, synchronizingWorkspaceTree: false) }
            guard reconcileObservedRetainedFileVersion(obs, for: session, canonicalURL: key) else {
                handleSessionAccess(url: key, isDirty: session.isDirty); return
            }
            adoptAnchoredFileBinding(
                activation.binding, for: session, preparedImageAssetAuthority: activation.preparedImageAssetAuthority
            )
            handleSessionAccess(url: key, isDirty: session.isDirty)
        case let .retired(canonicalURL):
            guard let ret = registry[canonicalURL].retiredSession, ret.session === session else {
                assertionFailure("Prepared retired reload activation changed before commit"); return
            }
            let id = ObjectIdentifier(session); let shouldRestart = registry[id].externalDiskInspectionTask != nil
            _ = advanceSessionLifecycle(for: session)
            guard installAnchoredFileSession(
                session,
                activation: activation,
                recordsLoadedText: false,
                reconcilesExternalChange: true
            )
            else { if shouldRestart { registry.cancelExternalDiskInspectionTask(for: id) }; return }
            if shouldRestart || registry[key].deferredExternalResolution != nil {
                handleExternalChange(for: session, advancingDiskEvent: false)
            }
            finishRetiredEditorDocumentSessionIfPossible(for: session)
        case .loaded:
            _ = installAnchoredFileSession(
                session,
                activation: activation,
                recordsLoadedText: true,
                reconcilesExternalChange: false
            )
        }
    }

    func activateAnchoredFileSession(
        at location: FSLocation,
        expecting expectedIdentity: WorkspaceFileSystemIdentity? = nil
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
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(priority: .utility) {
                try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: selectedRoot)
            }
            try await group.next()
        }
    }

    func prepareAnchoredWorkspaceReloadFile(rootAuthority: FSRootAuthority,
                                            candidateURL: URL) async throws -> PreparedWorkspaceReloadFile
    {
        let fileStore = registry.fileStore
        return try await withThrowingTaskGroup(of: PreparedWorkspaceReloadFile.self) { group in
            group.addTask(priority: .utility) {
                try Task.checkCancellation()
                let location = try rootAuthority.canonicalizedLocation(forFileURL: candidateURL)
                let read = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: location)
                try Task.checkCancellation()
                return .init(
                    location: location, file: read.result.file, metadata: read.result.metadata,
                    sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
                )
            }
            defer { group.cancelAll() }
            guard let file = try await group.next() else { throw CancellationError() }
            return file
        }
    }

    @discardableResult
    private func installAnchoredFileSession(
        _ session: DocumentSession, activation: PreparedAnchoredFileSessionActivation,
        recordsLoadedText: Bool, reconcilesExternalChange: Bool
    ) -> Bool {
        let key = activation.canonicalURL
        if shownSession !== session { moveCurrentAutosaveToBackground(for: shownSession) }
        registry.setWarmSession(session, at: key)
        if !reconcilesExternalChange { clearMissingFileActivationFence(at: key) }
        if recordsLoadedText {
            registry[key].lastKnownDiskHash = Self.contentHash(activation.file.text)
            registry[key].lastKnownDiskModificationDate = nil
        }
        setCurrentDocument(session, synchronizingWorkspaceTree: false)
        if reconcilesExternalChange {
            let obs = ObservedRetainedFileVersion(
                location: activation.binding.location, file: activation.file,
                identity: activation.binding.identity, sha256Digest: activation.binding.sha256Digest,
                preparedImageAssetAuthority: activation.preparedImageAssetAuthority
            )
            guard reconcileObservedRetainedFileVersion(obs, for: session, canonicalURL: key) else {
                handleSessionAccess(url: key, isDirty: session.isDirty); return false
            }
            clearMissingFileActivationFence(at: key)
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
        if rec.indeterminateWrite != nil, let ctx = rec.indeterminateWriteContext { return ctx.location }
        return rec.anchoredFileBinding?.location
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

    func handleAnchoredExternalChange(for session: DocumentSession, binding: AnchoredWorkspaceSessionFileBinding) {
        let key = binding.location.fileURL
        do {
            let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: binding.location)
            let obs = ObservedRetainedFileVersion(
                location: binding.location, result: read.result, preparedImageAssetAuthority: read.preparedAuthority
            )
            let changed = observedRetainedFileVersionDiffers(obs, for: session)
            guard reconcileObservedRetainedFileVersion(obs, for: session, canonicalURL: key) else { return }
            if changed {
                adoptAnchoredFileBinding(
                    .init(location: binding.location, identity: obs.identity, sha256Digest: obs.sha256Digest),
                    for: session, preparedImageAssetAuthority: obs.preparedImageAssetAuthority
                )
            }
        } catch WorkspaceAnchoredFileSystemError
            .missing { markSessionDetachedFromMissingFile(session, url: key) } catch {}
    }
}
