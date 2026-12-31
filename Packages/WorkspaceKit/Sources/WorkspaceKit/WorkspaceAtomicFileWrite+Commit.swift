import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    static func cleanupPreparedFailure(
        _ session: WriteSession, _ reason: WorkspaceAnchoredFileSystemError
    ) -> WorkspaceFileWriteOutcome {
        let prep = session.prepared
        let state = session.stagingCleaner.remove(
            .init(name: prep.name, location: prep.location, expectedID: prep.meta.identity, borrowedFD: prep.fd),
            unlinkCall: .cleanupTemporary
        )
        return postCleanup(session, reason, state)
    }

    static func commitExisting(_ session: WriteSession) -> WorkspaceFileWriteOutcome {
        guard case let .existing(origFD, origMeta, _, expected) = session.dest.target else {
            return notCommitted(.unreadable, .none)
        }
        do { try performSwap(session, origFD, origMeta, expected) } catch {
            return cleanupPreparedFailure(session, normalizedError(error))
        }
        session.dest.hooks.emit(.didCommit(.swap))
        let afterSwap = injectedError(session.dest.hooks, .afterRenameSwap)
        let displaced: DirectoryEntryIdentity
        switch captureDisplaced(session, origMeta, afterSwap) {
        case let .success(entry): displaced = entry
        case let .failure(err): return err.outcome
        }
        if let afterSwap { return rollbackExisting(session, afterSwap, displaced, origMeta) }
        return finalizeExisting(session, origFD, origMeta, expected, displaced)
    }

    static func commitMissing(_ session: WriteSession) -> WorkspaceFileWriteOutcome {
        let dest = session.dest
        do {
            try validateMissing(dest.parent, dest.leaf)
            try session.validateNamespaces()
            try checkCancellation()
            dest.hooks.emit(.willCommit(.exclusiveCreate))
            try dest.hooks.check(.renameExclusive)
            try session.validateNamespaces()
            try validatePrepared(session.prepared, parent: session.staging.fd, hooks: dest.hooks)
            try validateMissing(dest.parent, dest.leaf)
            let renamed = DarwinFS.renameNoFollow(
                from: session.staging.fd, session.prepared.name, to: dest.parent, dest.leaf, flags: UInt32(RENAME_EXCL)
            )
            guard renamed == 0 else {
                let code = errno
                throw code == EEXIST ? WorkspaceAnchoredFileSystemError.changedIdentity
                    : writeFailure(errorNumber: code, otherwise: .unreadable)
            }
        } catch { return cleanupPreparedFailure(session, normalizedError(error)) }

        dest.hooks.emit(.didCommit(.exclusiveCreate))
        do {
            try dest.hooks.check(.afterRenameExclusive)
            try dest.hooks.check(.validateCommittedLeaf)
            try validateCommittedLeaf(session)
            try dest.hooks.check(.syncCommittedDirectory)
            try syncDirectory(dest.parent)
            return try postflightDurable(session, .none)
        } catch { return rollbackMissing(session, normalizedError(error)) }
    }

    static func validatePrepared(_ prep: PreparedWrite, parent: Int32, hooks: Hooks) throws {
        try validateLeaf(parent, prep.name, prep.meta)
        try validatePreparedContent(prep, hooks)
    }

    static func validatePreparedContent(_ prep: PreparedWrite, _ hooks: Hooks) throws {
        try validateFileContent(prep.fd, prep.meta, forceRead: hooks.hasTestInstrumentation) { fd in
            try prep.expectedBytes.withUnsafeBytes { try fileContentsMatch(descriptor: fd, expected: $0) }
        }
    }

    static func validateFileContent(
        _ fd: Int32, _ meta: WorkspaceCoherentFileMetadata, forceRead: Bool, matches: (Int32) throws -> Bool
    ) throws {
        let before = try regularFileMetadata(descriptor: fd)
        guard before.identity == meta.identity else { throw WorkspaceAnchoredFileSystemError.changedIdentity }
        guard before.byteCount == meta.byteCount else { throw WorkspaceAnchoredFileSystemError.changedContent }
        let mtimeChanged = before.modificationSeconds != meta.modificationSeconds
            || before.modificationNanoseconds != meta.modificationNanoseconds
        guard forceRead || mtimeChanged || meta.byteCount <= 4096 else { return }
        let ok = try matches(fd)
        guard try regularFileMetadata(descriptor: fd) == before else { throw WorkspaceAnchoredFileSystemError.unstable }
        guard ok else { throw WorkspaceAnchoredFileSystemError.changedContent }
    }

    static func postCleanupOutcome(
        _ reason: WorkspaceAnchoredFileSystemError, _ artifactState: WorkspaceFileWriteArtifactState,
        _ probe: RecoveryProbe, _ dest: WriteDestination
    ) -> WorkspaceFileWriteOutcome {
        let (evidenceID, evidenceMeta) = preparedRecoveryEvidence(probe)
        var observed: DirectoryEntryIdentity??
        do {
            if case let .existing(fd, meta, _, _) = dest.target {
                guard try regularFileMetadata(descriptor: fd).identity == meta.identity else {
                    throw WorkspaceAnchoredFileSystemError.changedIdentity
                }
            }
            let current = try observeDestination(dest)
            observed = .some(current)
            try verifyUnchanged(dest.target, current)
            let retains = if case .retained = artifactState { true } else { false }
            return notCommitted(reason, artifactState, retains ? evidenceID : nil)
        } catch {
            let recovery = postCleanupArtifact(observed, evidenceID, artifactState, dest.location)
            return indeterminate(normalizedError(error), evidenceMeta, recovery)
        }
    }

    static func notCommitted(
        _ reason: WorkspaceAnchoredFileSystemError, _ state: WorkspaceFileWriteArtifactState,
        _ retainedID: WorkspaceFileSystemIdentity? = nil
    ) -> WorkspaceFileWriteOutcome {
        .notCommitted(.init(reason: reason, artifactState: state, retainedArtifactIdentity: retainedID))
    }

    static func indeterminate(
        _ reason: WorkspaceAnchoredFileSystemError, _ meta: WorkspaceCoherentFileMetadata?,
        _ state: WorkspaceFileWriteArtifactState
    ) -> WorkspaceFileWriteOutcome {
        .committedButIndeterminate(.init(reason: reason, preparedMetadata: meta, recoveryArtifact: state))
    }
}

private extension WorkspaceAnchoredFileSystem {
    struct OutcomeFailure: Error { let outcome: WorkspaceFileWriteOutcome }

    static func performSwap(
        _ session: WriteSession, _ origFD: Int32, _ origMeta: WorkspaceCoherentFileMetadata,
        _ expected: OriginalContent?
    ) throws {
        let dest = session.dest
        if let expected {
            try validateFileContent(origFD, origMeta, forceRead: dest.hooks.hasTestInstrumentation) {
                try expected.matches(descriptor: $0)
            }
        }
        try session.validateNamespaces()
        try validateLeaf(dest.parent, dest.leaf, origMeta)
        try checkCancellation()
        dest.hooks.emit(.willCommit(.swap))
        try dest.hooks.check(.renameSwap)
        try session.validateNamespaces()
        try validatePrepared(session.prepared, parent: session.staging.fd, hooks: dest.hooks)
        try validateLeaf(dest.parent, dest.leaf, origMeta)
        guard session.swap() == 0 else { throw writeFailure(errorNumber: errno, otherwise: .unreadable) }
    }

    static func captureDisplaced(
        _ session: WriteSession, _ origMeta: WorkspaceCoherentFileMetadata,
        _ afterSwap: WorkspaceAnchoredFileSystemError?
    ) -> Result<DirectoryEntryIdentity, OutcomeFailure> {
        let (staging, prep) = (session.staging, session.prepared)
        let displaced: DirectoryEntryIdentity
        do {
            try session.dest.hooks.check(.captureDisplacedEntry)
            displaced = try entryIdentity(staging.fd, prep.name)
            try validateEntry(staging.fd, prep.name, displaced)
            session.dest.hooks.emit(.displacedEntryCaptured)
        } catch {
            let state = session.stagingCleaner.state(
                named: prep.name,
                loc: prep.location,
                expectedID: origMeta.identity
            )
            return .failure(.init(outcome: indeterminate(afterSwap ?? normalizedError(error), prep.meta, state)))
        }
        guard displaced.isRegularFile, displaced.identity == origMeta.identity else {
            let err: WorkspaceAnchoredFileSystemError = displaced.fileType == S_IFLNK
                ? .symbolicLink : (displaced.fileType == S_IFREG ? .changedIdentity : .notRegularFile)
            return .failure(.init(outcome: indeterminate(
                afterSwap ?? err,
                prep.meta,
                .removalIndeterminate(prep.location)
            )))
        }
        return .success(displaced)
    }

    static func finalizeExisting(
        _ session: WriteSession, _ origFD: Int32, _ origMeta: WorkspaceCoherentFileMetadata,
        _ expected: OriginalContent?, _ displaced: DirectoryEntryIdentity
    ) -> WorkspaceFileWriteOutcome {
        let (dest, prep) = (session.dest, session.prepared)
        func checkCommitted() throws {
            try validateCommittedLeaf(session)
            try session.validateNamespaces()
            try validateEntry(session.staging.fd, prep.name, displaced)
            if let expected {
                try validateFileContent(origFD, origMeta, forceRead: dest.hooks.hasTestInstrumentation) {
                    try expected.matches(descriptor: $0)
                }
            }
        }
        do {
            try dest.hooks.check(.validateCommittedLeaf); try checkCommitted()
            try dest.hooks.check(.syncCommittedDirectory); try syncDirectory(dest.parent)
            try checkCommitted()
        } catch { return rollbackExisting(session, normalizedError(error), displaced, origMeta) }

        let target = ArtifactTarget(
            name: prep.name,
            location: prep.location,
            expectedID: displaced.identity,
            borrowedFD: origFD
        )
        let cleanup = session.stagingCleaner.removeResult(
            target,
            unlinkCall: .unlinkRollbackArtifact,
            syncCall: .syncCleanupDirectory
        )
        do { return try postflightDurable(session, cleanup.state) } catch {
            return indeterminate(normalizedError(error), prep.meta, cleanup.state)
        }
    }

    static func rollbackExisting(
        _ session: WriteSession, _ reason: WorkspaceAnchoredFileSystemError,
        _ displaced: DirectoryEntryIdentity, _ origMeta: WorkspaceCoherentFileMetadata
    ) -> WorkspaceFileWriteOutcome {
        let (dest, prep) = (session.dest, session.prepared)
        guard displaced.isRegularFile, displaced.identity == origMeta.identity else {
            return indeterminate(reason, prep.meta, .removalIndeterminate(prep.location))
        }
        dest.hooks.emit(.willRollback)
        var reversed = false
        do { try executeRollbackSwap(session, displaced, &reversed) } catch {
            let expectedID = reversed ? prep.meta.identity : displaced.identity
            let state = session.stagingCleaner.state(named: prep.name, loc: prep.location, expectedID: expectedID)
            return indeterminate(normalizedError(error), prep.meta, state)
        }
        return cleanupPreparedFailure(session, reason)
    }

    static func executeRollbackSwap(
        _ session: WriteSession,
        _ displaced: DirectoryEntryIdentity,
        _ reversed: inout Bool
    ) throws {
        let (dest, prep, staging) = (session.dest, session.prepared, session.staging)
        func checkBefore() throws {
            try session.validateNamespaces()
            try validateEntry(staging.fd, prep.name, displaced)
            try validateLeaf(dest.parent, dest.leaf, prep.meta)
        }
        try checkBefore(); try dest.hooks.check(.renameRollback)
        try checkBefore(); try dest.hooks.check(.renameRollbackAfterValidation)
        guard session.swap() == 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        reversed = true
        dest.hooks.emit(.didRollback)
        try session.validateNamespaces()
        try validateEntry(dest.parent, dest.leaf, displaced)
        try validateLeaf(staging.fd, prep.name, prep.meta)
        try dest.hooks.check(.syncRollbackDirectory); try syncDirectory(dest.parent)
        try dest.chain.validateNamespace(); try validateEntry(dest.parent, dest.leaf, displaced)
    }

    static func rollbackMissing(_ session: WriteSession,
                                _ reason: WorkspaceAnchoredFileSystemError) -> WorkspaceFileWriteOutcome
    {
        let (dest, prep) = (session.dest, session.prepared)
        dest.hooks.emit(.willRollback)
        let target = ArtifactTarget(
            name: dest.leaf,
            location: dest.location,
            expectedID: prep.meta.identity,
            borrowedFD: prep.fd
        )
        let removal = session.destCleaner.removeResult(
            target,
            unlinkCall: .unlinkCreatedDestination,
            syncCall: .syncRollbackDirectory
        )
        if removal.state == .none {
            dest.hooks.emit(.didRollback)
            return postCleanup(session, reason, .none)
        }
        return indeterminate(removal.failureReason ?? .cleanupFailed, prep.meta, removal.state)
    }

    static func postflightDurable(_ session: WriteSession,
                                  _ cleanupState: WorkspaceFileWriteArtifactState) throws -> WorkspaceFileWriteOutcome
    {
        let (dest, prep) = (session.dest, session.prepared)
        try validateCommittedLeaf(session)
        dest.hooks.emit(.postflight)
        let finalMeta = try regularFileMetadata(descriptor: prep.fd)
        try validateLeaf(dest.parent, dest.leaf, finalMeta)
        try validatePreparedContent(prep, dest.hooks)
        try dest.chain.validateNamespace()
        return .committedAndDurable(.init(
            metadata: finalMeta,
            cleanupState: cleanupState,
            sha256Digest: prep.expectedDigest
        ))
    }

    static func validateCommittedLeaf(_ session: WriteSession) throws {
        try checkCancellation()
        try session.dest.chain.validateNamespace()
        try validateLeaf(session.dest.parent, session.dest.leaf, session.prepared.meta)
        try validatePreparedContent(session.prepared, session.dest.hooks)
    }

    static func postCleanup(
        _ session: WriteSession, _ reason: WorkspaceAnchoredFileSystemError, _ state: WorkspaceFileWriteArtifactState
    ) -> WorkspaceFileWriteOutcome {
        let prep = session.prepared
        let probe = RecoveryProbe(
            fd: prep.fd,
            expectedID: prep.meta.identity,
            expectedBytes: prep.byteCount,
            expectedDigest: prep.expectedDigest
        )
        return postCleanupOutcome(reason, state, probe, session.dest)
    }

    static func injectedError(_ hooks: Hooks, _ call: InjectedCall) -> WorkspaceAnchoredFileSystemError? {
        do { try hooks.check(call); return nil } catch { return normalizedError(error) }
    }

    static func observeDestination(_ dest: WriteDestination) throws -> DirectoryEntryIdentity? {
        try dest.chain.validateNamespace()
        let result = Result { try entryIdentity(dest.parent, dest.leaf) }
        try dest.chain.validateNamespace()
        return switch result {
        case let .success(entry): entry
        case let .failure(err) where normalizedError(err) == .missing: nil
        case let .failure(err): throw err
        }
    }

    static func verifyUnchanged(_ target: WriteTarget, _ current: DirectoryEntryIdentity?) throws {
        switch (target, current) {
        case let (.existing(_, meta, _, _), .some(entry))
            where entry.isRegularFile && entry.identity == meta.identity: return
        case (.missing, .none): return
        default: throw WorkspaceAnchoredFileSystemError.changedIdentity
        }
    }

    static func postCleanupArtifact(
        _ observed: DirectoryEntryIdentity??, _ evidenceID: WorkspaceFileSystemIdentity?,
        _ state: WorkspaceFileWriteArtifactState, _ loc: WorkspaceFileSystemLocation
    ) -> WorkspaceFileWriteArtifactState {
        if case let .some(.some(entry)) = observed, entry.isRegularFile, let id = evidenceID, entry.identity == id {
            return .retained(loc)
        }
        return (observed == nil && state == .none) ? .removalIndeterminate(loc) : state
    }

    static func preparedRecoveryEvidence(_ probe: RecoveryProbe)
        -> (WorkspaceFileSystemIdentity?, WorkspaceCoherentFileMetadata?)
    {
        guard let initial = try? regularFileMetadata(descriptor: probe.fd),
              probe.expectedID == nil || probe.expectedID == initial.identity
        else { return (nil, nil) }
        do {
            return try $ignoresInheritedTaskCancellation.withValue(true) {
                guard initial.byteCount == probe.expectedBytes,
                      try SHA256Hex.digest(descriptor: probe.fd) == probe.expectedDigest
                else { throw WorkspaceAnchoredFileSystemError.changedContent }
                let finalMeta = try regularFileMetadata(descriptor: probe.fd)
                guard finalMeta == initial else { throw WorkspaceAnchoredFileSystemError.unstable }
                return (finalMeta.identity, finalMeta)
            }
        } catch { return (initial.identity, nil) }
    }
}
