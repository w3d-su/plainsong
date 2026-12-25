import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    struct ArtifactRemovalContext {
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let hooks: Hooks
    }

    struct ArtifactRemovalResult {
        let state: WorkspaceFileWriteArtifactState
        let failureReason: WorkspaceAnchoredFileSystemError?
    }

    struct PreparedRecoveryMaterial {
        let descriptor: Int32
        let expectedIdentity: WorkspaceFileSystemIdentity?
        let expectedByteCount: Int64
        let expectedSHA256Digest: String

        init(_ prepared: PreparedWrite) {
            descriptor = prepared.descriptor
            expectedIdentity = prepared.metadata.identity
            expectedByteCount = prepared.expectedByteCount
            expectedSHA256Digest = prepared.expectedSHA256Digest
        }

        init(_ error: TemporaryPreparationError) {
            descriptor = error.descriptor
            expectedIdentity = error.expectedIdentity
            expectedByteCount = error.expectedByteCount
            expectedSHA256Digest = error.expectedSHA256Digest
        }
    }

    enum PostCleanupDestinationExpectation {
        case existing(descriptor: Int32, metadata: WorkspaceCoherentFileMetadata)
        case missing
    }

    struct PostCleanupDestinationContext {
        let expectation: PostCleanupDestinationExpectation
        let location: WorkspaceFileSystemLocation
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let leaf: String

        init(
            target: WriteTarget,
            location: WorkspaceFileSystemLocation,
            chain: DirectoryDescriptorChain,
            parentDescriptor: Int32,
            leaf: String
        ) {
            expectation = switch target {
            case let .existing(fd, meta, _, _): .existing(descriptor: fd, metadata: meta)
            case .missing: .missing
            }
            self.location = location; self.chain = chain; self.parentDescriptor = parentDescriptor; self.leaf = leaf
        }

        init(existing context: ExistingWriteContext) {
            expectation = .existing(descriptor: context.originalDescriptor, metadata: context.originalMetadata)
            location = context.commit.location; chain = context.commit.chain
            parentDescriptor = context.commit.parentDescriptor; leaf = context.commit.leaf
        }

        init(missing context: WriteCommitContext) {
            expectation = .missing
            location = context.location; chain = context.chain
            parentDescriptor = context.parentDescriptor; leaf = context.leaf
        }
    }

    private enum ArtifactIdentityObservation {
        case matchesExpected, missingOrDifferent
        case inspectionFailed(WorkspaceAnchoredFileSystemError)
    }

    private enum PostCleanupDestinationObservation {
        case entry(DirectoryEntryIdentity), missing
    }

    static func postCleanupOutcome(
        reason: WorkspaceAnchoredFileSystemError,
        artifactState: WorkspaceFileWriteArtifactState,
        prepared: PreparedRecoveryMaterial,
        context: PostCleanupDestinationContext
    ) -> WorkspaceFileWriteOutcome {
        let evidence = preparedRecoveryEvidence(prepared)
        var observation: PostCleanupDestinationObservation?
        do {
            if case let .existing(fd, meta) = context.expectation {
                guard try regularFileMetadata(descriptor: fd).identity == meta.identity else {
                    throw WorkspaceAnchoredFileSystemError.changedIdentity
                }
            }
            let current = try observePostCleanupDestination(context: context)
            observation = current
            switch (context.expectation, current) {
            case let (.existing(_, meta), .entry(entry)) where entry.isRegularFile && entry.identity == meta.identity:
                break
            case (.missing, .missing):
                break
            default:
                throw WorkspaceAnchoredFileSystemError.changedIdentity
            }
            let retains = if case .retained = artifactState { true } else { false }
            return notCommitted(
                reason: reason,
                artifactState: artifactState,
                retainedArtifactIdentity: retains ? evidence.0 : nil
            )
        } catch {
            let recoveryArtifact: WorkspaceFileWriteArtifactState = if case let .entry(entry) = observation,
                                                                       entry.isRegularFile, let expectedID = evidence.0,
                                                                       entry.identity == expectedID
            {
                .retained(context.location)
            } else if observation == nil, artifactState == .none {
                .removalIndeterminate(context.location)
            } else {
                artifactState
            }
            return indeterminate(
                reason: normalizedError(error),
                preparedMetadata: evidence.1,
                artifactState: recoveryArtifact
            )
        }
    }

    private static func observePostCleanupDestination(context: PostCleanupDestinationContext) throws
        -> PostCleanupDestinationObservation
    {
        try context.chain.validateNamespace()
        let result = Result { try directoryEntryIdentity(
            parentDescriptor: context.parentDescriptor,
            component: context.leaf
        ) }
        try context.chain.validateNamespace()
        switch result {
        case let .success(entry): return .entry(entry)
        case let .failure(error):
            if normalizedError(error) == .missing { return .missing }
            throw error
        }
    }

    private static func preparedRecoveryEvidence(
        _ prepared: PreparedRecoveryMaterial
    ) -> (WorkspaceFileSystemIdentity?, WorkspaceCoherentFileMetadata?) {
        guard let initial = try? regularFileMetadata(descriptor: prepared.descriptor),
              prepared.expectedIdentity == nil || prepared.expectedIdentity == initial.identity
        else { return (nil, nil) }
        do {
            return try $ignoresInheritedTaskCancellation.withValue(true) {
                guard initial.byteCount == prepared.expectedByteCount,
                      try SHA256Hex.digest(descriptor: prepared.descriptor) == prepared.expectedSHA256Digest
                else { throw WorkspaceAnchoredFileSystemError.changedContent }
                let finalMeta = try regularFileMetadata(descriptor: prepared.descriptor)
                guard finalMeta == initial else { throw WorkspaceAnchoredFileSystemError.unstable }
                return (finalMeta.identity, finalMeta)
            }
        } catch {
            return (initial.identity, nil)
        }
    }

    static func rollbackExistingWrite(
        reason: WorkspaceAnchoredFileSystemError,
        displacedEntry: DirectoryEntryIdentity,
        context: ExistingWriteContext
    ) -> WorkspaceFileWriteOutcome {
        let commit = context.commit
        let prepared = commit.prepared
        guard displacedEntry.isRegularFile, displacedEntry.identity == context.originalMetadata.identity else {
            return indeterminate(
                reason: reason,
                preparedMetadata: prepared.metadata,
                artifactState: .removalIndeterminate(prepared.location)
            )
        }
        commit.hooks.emit(.willRollback)
        var didReverseSwap = false
        do {
            try validateBeforeRollbackSwap(commit: commit, displaced: displacedEntry)
            try commit.hooks.check(.renameRollback)
            try validateBeforeRollbackSwap(commit: commit, displaced: displacedEntry)
            try commit.hooks.check(.renameRollbackAfterValidation)
            guard commit.swapStagedNameWithLeaf() == 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
            didReverseSwap = true
            commit.hooks.emit(.didRollback)
            try commit.validateNamespaces()
            try validateNameStillReferencesEntry(
                parentDescriptor: commit.parentDescriptor,
                leaf: commit.leaf,
                entry: displacedEntry
            )
            try validateNameStillReferencesDescriptor(
                parentDescriptor: commit.staging.descriptor,
                leaf: prepared.name,
                metadata: prepared.metadata
            )
            try commit.hooks.check(.syncRollbackDirectory)
            try syncDirectory(commit.parentDescriptor)
            try commit.chain.validateNamespace()
            try validateNameStillReferencesEntry(
                parentDescriptor: commit.parentDescriptor,
                leaf: commit.leaf,
                entry: displacedEntry
            )
        } catch {
            let expectedID = didReverseSwap ? prepared.metadata.identity : displacedEntry.identity
            return indeterminate(
                reason: normalizedError(error), preparedMetadata: prepared.metadata,
                artifactState: artifactState(
                    named: prepared.name, location: prepared.location,
                    expectedIdentity: expectedID, context: commit.artifactRemovalContext
                )
            )
        }
        let state = removeArtifact(
            named: prepared.name, location: prepared.location, expectedIdentity: prepared.metadata.identity,
            borrowedDescriptor: prepared.descriptor, context: commit.artifactRemovalContext,
            unlinkCall: .cleanupTemporary
        )
        return postCleanupOutcome(
            reason: reason, artifactState: state, prepared: PreparedRecoveryMaterial(prepared),
            context: PostCleanupDestinationContext(existing: context)
        )
    }

    private static func validateBeforeRollbackSwap(
        commit: WriteCommitContext,
        displaced: DirectoryEntryIdentity
    ) throws {
        try commit.validateNamespaces()
        try validateNameStillReferencesEntry(
            parentDescriptor: commit.staging.descriptor,
            leaf: commit.prepared.name,
            entry: displaced
        )
        try validateNameStillReferencesDescriptor(
            parentDescriptor: commit.parentDescriptor,
            leaf: commit.leaf,
            metadata: commit.prepared.metadata
        )
    }

    static func rollbackMissingWrite(reason: WorkspaceAnchoredFileSystemError,
                                     context: WriteCommitContext) -> WorkspaceFileWriteOutcome
    {
        context.hooks.emit(.willRollback)
        let removal = removeArtifactResult(
            named: context.leaf, location: context.location, expectedIdentity: context.prepared.metadata.identity,
            borrowedDescriptor: context.prepared.descriptor, context: context.destinationRemovalContext,
            unlinkCall: .unlinkCreatedDestination, syncCall: .syncRollbackDirectory
        )
        if removal.state == .none {
            context.hooks.emit(.didRollback)
            return postCleanupOutcome(
                reason: reason, artifactState: .none, prepared: PreparedRecoveryMaterial(context.prepared),
                context: PostCleanupDestinationContext(missing: context)
            )
        }
        return indeterminate(
            reason: removal.failureReason ?? .cleanupFailed, preparedMetadata: context.prepared.metadata,
            artifactState: removal.state
        )
    }

    static func removeArtifact(
        named name: String,
        location: WorkspaceFileSystemLocation,
        expectedIdentity: WorkspaceFileSystemIdentity?,
        borrowedDescriptor: Int32?,
        context: ArtifactRemovalContext,
        unlinkCall: InjectedCall
    ) -> WorkspaceFileWriteArtifactState {
        removeArtifactResult(
            named: name, location: location, expectedIdentity: expectedIdentity,
            borrowedDescriptor: borrowedDescriptor, context: context,
            unlinkCall: unlinkCall, syncCall: .syncCleanupDirectory
        ).state
    }

    static func removeArtifactResult(
        named name: String,
        location: WorkspaceFileSystemLocation,
        expectedIdentity: WorkspaceFileSystemIdentity?,
        borrowedDescriptor: Int32?,
        context: ArtifactRemovalContext,
        unlinkCall: InjectedCall,
        syncCall: InjectedCall
    ) -> ArtifactRemovalResult {
        guard let expectedIdentity else {
            return ArtifactRemovalResult(state: .removalIndeterminate(location), failureReason: .cleanupFailed)
        }
        let parent = context.parentDescriptor
        do {
            try context.chain.validateNamespace()
            try validateArtifactIdentity(parentDescriptor: parent, name: name, expectedIdentity: expectedIdentity)
        } catch {
            return ArtifactRemovalResult(state: .removalIndeterminate(location), failureReason: normalizedError(error))
        }

        let qName = ".plainsong-cleanup-\(UUID().uuidString).tmp"
        guard let qLocation = location.sibling(named: qName) else {
            return ArtifactRemovalResult(
                state: artifactState(
                    named: name,
                    location: location,
                    expectedIdentity: expectedIdentity,
                    context: context
                ),
                failureReason: .cleanupFailed
            )
        }
        do {
            try context.hooks.check(unlinkCall)
            try context.chain.validateNamespace()
            try validateArtifactIdentity(parentDescriptor: parent, name: name, expectedIdentity: expectedIdentity)
            try context.hooks.check(.renameQuarantinedArtifactAfterValidation)
        } catch {
            return ArtifactRemovalResult(
                state: artifactState(
                    named: name,
                    location: location,
                    expectedIdentity: expectedIdentity,
                    context: context
                ),
                failureReason: normalizedError(error)
            )
        }
        guard secureRename(parentDescriptor: parent, from: name, to: qName, flags: UInt32(RENAME_EXCL)) == 0 else {
            return ArtifactRemovalResult(
                state: artifactState(
                    named: name,
                    location: location,
                    expectedIdentity: expectedIdentity,
                    context: context
                ),
                failureReason: .cleanupFailed
            )
        }

        let candidates = [(qName, qLocation), (name, location)]
        let failQ: (Error) -> ArtifactRemovalResult = { err in
            ArtifactRemovalResult(
                state: artifactState(
                    candidates: candidates,
                    fallback: qLocation,
                    expectedIdentity: expectedIdentity,
                    context: context
                ),
                failureReason: normalizedError(err)
            )
        }

        var ownedFD: OwnedFD?
        let checkFD: Int32
        do {
            try context.chain.validateNamespace()
            try validateArtifactIdentity(parentDescriptor: parent, name: qName, expectedIdentity: expectedIdentity)
            if let borrowedDescriptor {
                checkFD = borrowedDescriptor
            } else {
                let opened = try openFile(
                    parentDescriptor: parent,
                    leaf: qName,
                    flags: O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
                )
                checkFD = opened.rawValue
                ownedFD = consume opened
            }
            guard try regularFileMetadata(descriptor: checkFD).identity == expectedIdentity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            try context.hooks.check(.unlinkQuarantinedArtifact)
            try context.chain.validateNamespace()
            try validateArtifactIdentity(parentDescriptor: parent, name: qName, expectedIdentity: expectedIdentity)
            guard try regularFileMetadata(descriptor: checkFD).identity == expectedIdentity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            try context.hooks.check(.unlinkQuarantinedArtifactAfterValidation)
        } catch {
            _ = ownedFD
            return failQ(error)
        }
        _ = ownedFD

        guard unlink(parentDescriptor: parent, name: qName) == 0 else {
            return ArtifactRemovalResult(
                state: artifactState(
                    named: qName,
                    location: qLocation,
                    expectedIdentity: expectedIdentity,
                    context: context
                ),
                failureReason: .cleanupFailed
            )
        }
        do {
            try context.chain.validateNamespace()
            try context.hooks.check(syncCall)
            try syncDirectory(parent)
            for (candName, candLoc) in candidates {
                switch observeArtifact(
                    parentDescriptor: parent,
                    name: candName,
                    expectedIdentity: expectedIdentity,
                    context: context
                ) {
                case .matchesExpected: return ArtifactRemovalResult(
                        state: .retained(candLoc),
                        failureReason: .cleanupFailed
                    )
                case .missingOrDifferent: continue
                case let .inspectionFailed(err): return ArtifactRemovalResult(
                        state: .removalIndeterminate(qLocation),
                        failureReason: err
                    )
                }
            }
            return ArtifactRemovalResult(state: .none, failureReason: nil)
        } catch {
            return ArtifactRemovalResult(state: .removalIndeterminate(qLocation), failureReason: normalizedError(error))
        }
    }

    private static func validateArtifactIdentity(
        parentDescriptor: Int32,
        name: String,
        expectedIdentity: WorkspaceFileSystemIdentity
    ) throws {
        let entry = try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: name)
        guard entry.isRegularFile, entry.identity == expectedIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private static func observeArtifact(
        parentDescriptor: Int32,
        name: String,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) -> ArtifactIdentityObservation {
        do { try context.chain.validateNamespace() } catch { return .inspectionFailed(normalizedError(error)) }
        let result = Result { try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: name) }
        do { try context.chain.validateNamespace() } catch { return .inspectionFailed(normalizedError(error)) }
        switch result {
        case let .success(entry): return entry.isRegularFile && entry
            .identity == expectedIdentity ? .matchesExpected : .missingOrDifferent
        case let .failure(err): return normalizedError(err) == .missing ? .missingOrDifferent :
            .inspectionFailed(normalizedError(err))
        }
    }

    static func artifactState(
        named name: String,
        location: WorkspaceFileSystemLocation,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) -> WorkspaceFileWriteArtifactState {
        artifactState(
            candidates: [(name, location)],
            fallback: location,
            expectedIdentity: expectedIdentity,
            context: context
        )
    }

    static func artifactState(
        candidates: [(name: String, location: WorkspaceFileSystemLocation)],
        fallback: WorkspaceFileSystemLocation,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) -> WorkspaceFileWriteArtifactState {
        for (name, loc) in candidates {
            switch observeArtifact(
                parentDescriptor: context.parentDescriptor,
                name: name,
                expectedIdentity: expectedIdentity,
                context: context
            ) {
            case .matchesExpected: return .retained(loc)
            case .missingOrDifferent: continue
            case .inspectionFailed: return .removalIndeterminate(fallback)
            }
        }
        return .removalIndeterminate(fallback)
    }

    static func notCommitted(
        reason: WorkspaceAnchoredFileSystemError,
        artifactState: WorkspaceFileWriteArtifactState,
        retainedArtifactIdentity: WorkspaceFileSystemIdentity? = nil
    ) -> WorkspaceFileWriteOutcome {
        .notCommitted(.init(
            reason: reason,
            artifactState: artifactState,
            retainedArtifactIdentity: retainedArtifactIdentity
        ))
    }

    static func durable(
        metadata: WorkspaceCoherentFileMetadata,
        cleanupState: WorkspaceFileWriteArtifactState,
        sha256Digest: String
    ) -> WorkspaceFileWriteOutcome {
        .committedAndDurable(.init(metadata: metadata, cleanupState: cleanupState, sha256Digest: sha256Digest))
    }

    static func indeterminate(
        reason: WorkspaceAnchoredFileSystemError,
        preparedMetadata: WorkspaceCoherentFileMetadata?,
        artifactState: WorkspaceFileWriteArtifactState
    ) -> WorkspaceFileWriteOutcome {
        .committedButIndeterminate(.init(
            reason: reason,
            preparedMetadata: preparedMetadata,
            recoveryArtifact: artifactState
        ))
    }
}
