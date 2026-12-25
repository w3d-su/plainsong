import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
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
            self.location = location
            self.chain = chain
            self.parentDescriptor = parentDescriptor
            self.leaf = leaf
        }

        init(existing context: ExistingWriteContext) {
            expectation = .existing(descriptor: context.originalDescriptor, metadata: context.originalMetadata)
            location = context.commit.location
            chain = context.commit.chain
            parentDescriptor = context.commit.parentDescriptor
            leaf = context.commit.leaf
        }

        init(missing context: WriteCommitContext) {
            expectation = .missing
            location = context.location
            chain = context.chain
            parentDescriptor = context.parentDescriptor
            leaf = context.leaf
        }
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

    private static func observePostCleanupDestination(
        context: PostCleanupDestinationContext
    ) throws -> PostCleanupDestinationObservation {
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
            try executeRollbackSwap(commit: commit, displaced: displacedEntry, didReverseSwap: &didReverseSwap)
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
        let target = ArtifactRemovalTarget(
            name: prepared.name, location: prepared.location,
            expectedIdentity: prepared.metadata.identity, borrowedDescriptor: prepared.descriptor
        )
        let state = removeArtifact(target, context: commit.artifactRemovalContext, unlinkCall: .cleanupTemporary)
        return postCleanupOutcome(
            reason: reason, artifactState: state, prepared: PreparedRecoveryMaterial(prepared),
            context: PostCleanupDestinationContext(existing: context)
        )
    }

    private static func executeRollbackSwap(
        commit: WriteCommitContext,
        displaced: DirectoryEntryIdentity,
        didReverseSwap: inout Bool
    ) throws {
        let prepared = commit.prepared
        try validateBeforeRollbackSwap(commit: commit, displaced: displaced)
        try commit.hooks.check(.renameRollback)
        try validateBeforeRollbackSwap(commit: commit, displaced: displaced)
        try commit.hooks.check(.renameRollbackAfterValidation)
        guard commit.swapStagedNameWithLeaf() == 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        didReverseSwap = true
        commit.hooks.emit(.didRollback)
        try commit.validateNamespaces()
        try validateNameStillReferencesEntry(
            parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, entry: displaced
        )
        try validateNameStillReferencesDescriptor(
            parentDescriptor: commit.staging.descriptor, leaf: prepared.name, metadata: prepared.metadata
        )
        try commit.hooks.check(.syncRollbackDirectory)
        try syncDirectory(commit.parentDescriptor)
        try commit.chain.validateNamespace()
        try validateNameStillReferencesEntry(
            parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, entry: displaced
        )
    }

    private static func validateBeforeRollbackSwap(
        commit: WriteCommitContext,
        displaced: DirectoryEntryIdentity
    ) throws {
        try commit.validateNamespaces()
        try validateNameStillReferencesEntry(
            parentDescriptor: commit.staging.descriptor, leaf: commit.prepared.name, entry: displaced
        )
        try validateNameStillReferencesDescriptor(
            parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, metadata: commit.prepared.metadata
        )
    }

    static func rollbackMissingWrite(
        reason: WorkspaceAnchoredFileSystemError,
        context: WriteCommitContext
    ) -> WorkspaceFileWriteOutcome {
        context.hooks.emit(.willRollback)
        let target = ArtifactRemovalTarget(
            name: context.leaf, location: context.location,
            expectedIdentity: context.prepared.metadata.identity, borrowedDescriptor: context.prepared.descriptor
        )
        let removal = removeArtifactResult(
            target, context: context.destinationRemovalContext,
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
            reason: removal.failureReason ?? .cleanupFailed,
            preparedMetadata: context.prepared.metadata,
            artifactState: removal.state
        )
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
