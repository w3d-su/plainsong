import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func prepareAnchoredFileSessionActivation(
        file: MarkdownFile, at location: WorkspaceFileSystemLocation,
        metadata: WorkspaceCoherentFileMetadata, sha256Digest: String,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil,
        excludingRecoveryID: UUID? = nil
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
            guard let url = sessionStateURL(for: cached), exactFileURLSpellingMatches(url, key) else {
                throw AppStateError.invalidSessionIdentity(key)
            }
            try validateReusableAnchoredSession(cached, at: location)
            return PreparedAnchoredFileSessionActivation(
                canonicalURL: key, file: file, binding: binding, session: cached,
                source: .cached, preparedImageAssetAuthority: preparedImageAssetAuthority
            )
        }
        let retiredMatches = registry.table.urls.compactMap { url, record -> (
            URL,
            RetiredEditorDocumentSession
        )? in
            guard let retirement = record.retiredSession,
                  let retiredURL = sessionStateURL(for: retirement.session),
                  exactFileURLSpellingMatches(retiredURL, key)
            else { return nil }
            return (url, retirement)
        }
        if retiredMatches.count == 1, let match = retiredMatches.first {
            try validateReusableAnchoredSession(match.1.session, at: location)
            return PreparedAnchoredFileSessionActivation(
                canonicalURL: key, file: file, binding: binding, session: match.1.session,
                source: .retired(canonicalURL: match.0), preparedImageAssetAuthority: preparedImageAssetAuthority
            )
        }
        return PreparedAnchoredFileSessionActivation(
            canonicalURL: key, file: file, binding: binding,
            session: DocumentSession(opening: file.text, url: file.url, fileKind: file.fileKind),
            source: .loaded, preparedImageAssetAuthority: preparedImageAssetAuthority
        )
    }

    private func validateReusableAnchoredSession(
        _ session: DocumentSession,
        at location: WorkspaceFileSystemLocation
    ) throws {
        let id = ObjectIdentifier(session)
        guard !registry.table[session: id].hasIndeterminateMutation else {
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }
        if let binding = registry.table[session: id].anchoredFileBinding, binding.location != location {
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }
        if let context = registry.table[session: id].indeterminateWriteContext, context.location != location {
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }
    }

    func commitAnchoredFileSessionActivation(_ activation: PreparedAnchoredFileSessionActivation) {
        let key = activation.canonicalURL
        let session = activation.session
        let observation = ObservedRetainedFileVersion(
            location: activation.binding.location, file: activation.file,
            identity: activation.binding.identity, sha256Digest: activation.binding.sha256Digest,
            preparedImageAssetAuthority: activation.preparedImageAssetAuthority
        )
        switch activation.source {
        case .cached:
            if session !== shownSession { setCurrentDocument(session, synchronizingWorkspaceTree: false) }
            guard reconcileObservedRetainedFileVersion(observation, for: session, canonicalURL: key) else {
                handleSessionAccess(url: key, isDirty: session.isDirty); return
            }
            adoptAnchoredFileBinding(
                activation.binding, for: session, preparedImageAssetAuthority: activation.preparedImageAssetAuthority
            )
            handleSessionAccess(url: key, isDirty: session.isDirty)
        case let .retired(canonicalURL):
            guard let retirement = registry.table[url: canonicalURL].retiredSession,
                  retirement.session === session
            else {
                assertionFailure("Prepared retired reload activation changed before commit"); return
            }
            let id = ObjectIdentifier(session)
            let shouldRestart = registry.table[session: id].externalDiskInspectionTask != nil
            _ = advanceSessionLifecycle(for: session)
            guard installAnchoredFileSession(
                session,
                activation: activation,
                recordsLoadedText: false,
                reconcilesExternalChange: true
            ) else {
                if shouldRestart { registry.cancelExternalDiskInspectionTask(for: id) }
                return
            }
            if shouldRestart || registry.table[url: key].deferredExternalResolution != nil {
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
        at location: WorkspaceFileSystemLocation, expecting expectedIdentity: WorkspaceFileSystemIdentity? = nil
    ) throws {
        let preparedRead = try prepareEditorImageAssetDocumentRead(
            fileStore: registry.fileStore, at: location, expecting: expectedIdentity
        )
        let result = preparedRead.result
        let activation = try prepareAnchoredFileSessionActivation(
            file: result.file, at: location, metadata: result.metadata,
            sha256Digest: result.sha256Digest, preparedImageAssetAuthority: preparedRead.preparedAuthority
        )
        commitAnchoredFileSessionActivation(activation)
    }

    func proveSelectedRootStillNamesCapture(
        selectedRoot: URL, rootAuthority: WorkspaceFileSystemRootAuthority
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(priority: .utility) {
                try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: selectedRoot)
            }
            try await group.next()
        }
    }

    func prepareAnchoredWorkspaceReloadFile(
        rootAuthority: WorkspaceFileSystemRootAuthority, candidateURL: URL
    ) async throws -> PreparedWorkspaceReloadFile {
        let fileStore = registry.fileStore
        return try await withThrowingTaskGroup(of: PreparedWorkspaceReloadFile.self) { group in
            group.addTask(priority: .utility) {
                try Task.checkCancellation()
                let location = try rootAuthority.canonicalizedLocation(forFileURL: candidateURL)
                let preparedRead = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: location)
                let result = preparedRead.result
                try Task.checkCancellation()
                return PreparedWorkspaceReloadFile(
                    location: location, file: result.file, metadata: result.metadata,
                    sha256Digest: result.sha256Digest, preparedImageAssetAuthority: preparedRead.preparedAuthority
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
            registry.table[url: key].lastKnownDiskHash = Self.contentHash(activation.file.text)
            registry.table[url: key].lastKnownDiskModificationDate = nil
        }
        setCurrentDocument(session, synchronizingWorkspaceTree: false)
        if reconcilesExternalChange {
            let observation = ObservedRetainedFileVersion(
                location: activation.binding.location, file: activation.file,
                identity: activation.binding.identity, sha256Digest: activation.binding.sha256Digest,
                preparedImageAssetAuthority: activation.preparedImageAssetAuthority
            )
            guard reconcileObservedRetainedFileVersion(observation, for: session, canonicalURL: key) else {
                handleSessionAccess(url: key, isDirty: session.isDirty); return false
            }
            clearMissingFileActivationFence(at: key)
        }
        adoptAnchoredFileBinding(
            activation.binding, for: session, preparedImageAssetAuthority: activation.preparedImageAssetAuthority
        )
        handleSessionAccess(url: key, isDirty: session.isDirty)
        return true
    }

    private func clearMissingFileActivationFence(at key: URL) {
        registry.setDetached(false, for: key)
        if let prompt = windowState.missingFilePrompt,
           exactFileURLSpellingMatches(prompt.fileURL, key) { windowState.missingFilePrompt = nil }
    }

    func anchoredSessionFileBinding(for session: DocumentSession) -> AnchoredWorkspaceSessionFileBinding? {
        registry.table[session: ObjectIdentifier(session)].anchoredFileBinding
    }

    func retainedAnchoredSessionLocation(for session: DocumentSession) -> WorkspaceFileSystemLocation? {
        let id = ObjectIdentifier(session)
        if registry.table[session: id].indeterminateWrite != nil,
           let ctx = registry.table[session: id].indeterminateWriteContext { return ctx.location }
        return registry.table[session: id].anchoredFileBinding?.location
    }

    func sessionStateURL(for session: DocumentSession) -> URL? {
        if let location = retainedAnchoredSessionLocation(for: session) { return location.fileURL }
        switch registry.table[session: ObjectIdentifier(session)].unanchoredOwnershipProof {
        case .untitled: return nil
        case let .proven(proof): return proof.location.fileURL
        case let .unavailable(fileURL): return fileURL
        case nil: return session.fileURL
        }
    }

    func recordKnownSessionDiskText(_ text: String, for session: DocumentSession, canonicalURL: URL) {
        if anchoredSessionFileBinding(for: session) != nil {
            registry.table[url: canonicalURL].lastKnownDiskHash = Self.contentHash(text)
            registry.table[url: canonicalURL].lastKnownDiskModificationDate = nil
        } else {
            recordKnownDiskText(text, for: canonicalURL)
        }
    }

    func handleAnchoredExternalChange(for session: DocumentSession, binding: AnchoredWorkspaceSessionFileBinding) {
        let key = binding.location.fileURL
        do {
            let preparedRead = try prepareEditorImageAssetDocumentRead(
                fileStore: registry.fileStore,
                at: binding.location
            )
            let observation = ObservedRetainedFileVersion(
                location: binding.location, result: preparedRead.result,
                preparedImageAssetAuthority: preparedRead.preparedAuthority
            )
            let changed = observedRetainedFileVersionDiffers(observation, for: session)
            guard reconcileObservedRetainedFileVersion(observation, for: session, canonicalURL: key) else { return }
            if changed {
                adoptAnchoredFileBinding(
                    AnchoredWorkspaceSessionFileBinding(
                        location: binding.location, identity: observation.identity,
                        sha256Digest: observation.sha256Digest
                    ),
                    for: session, preparedImageAssetAuthority: observation.preparedImageAssetAuthority
                )
            }
        } catch WorkspaceAnchoredFileSystemError.missing {
            markSessionDetachedFromMissingFile(session, url: key)
        } catch {}
    }
}

struct PreparedAnchoredFileSessionActivation {
    enum Source { case cached, retired(canonicalURL: URL), loaded }
    let canonicalURL: URL
    let file: MarkdownFile
    let binding: AnchoredWorkspaceSessionFileBinding
    let session: DocumentSession
    let source: Source
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
}

struct PreparedWorkspaceReloadFile {
    let location: WorkspaceFileSystemLocation
    let file: MarkdownFile
    let metadata: WorkspaceCoherentFileMetadata
    let sha256Digest: String
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
}

struct AnchoredWorkspaceSessionFileBinding: Equatable {
    let location: WorkspaceFileSystemLocation
    let identity: WorkspaceFileSystemIdentity
    let sha256Digest: String
}

struct IndeterminateSessionWriteContext: Equatable {
    let location: WorkspaceFileSystemLocation
    let preparedSHA256Digest: String
}
