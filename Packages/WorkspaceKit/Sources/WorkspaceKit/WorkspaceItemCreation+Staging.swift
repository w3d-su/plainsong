import Darwin
import Foundation

extension WorkspaceAnchoredItemCreator {
    private struct StagedParentContext {
        let staging: WorkspaceFileSystemLocation
        let destination: WorkspaceFileSystemLocation
        let chain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain
        let parent: Int32
        let leaf: String
        let rootExpectation: WorkspaceItemMutationExpectation
    }

    static func prepareFileArtifact(
        at staging: WorkspaceFileSystemLocation,
        destination: WorkspaceFileSystemLocation,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> StagingPreparation {
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: staging) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(at: staging, hooks: hooks) { chain, parent, leaf in
                    let context = StagedParentContext(
                        staging: staging, destination: destination, chain: chain,
                        parent: parent, leaf: leaf,
                        rootExpectation: staging.rootAuthority.directoryMutationExpectation
                    )
                    return try createAndVerifyStagedFile(context, hooks: hooks)
                }
            }
        } catch {
            return .failed(.notCreated(creationFailure(for: error)))
        }
    }

    private static func createAndVerifyStagedFile(
        _ context: StagedParentContext,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) throws -> StagingPreparation {
        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
            parentDescriptor: context.parent, expectation: context.rootExpectation
        )
        do {
            try WorkspaceAnchoredFileSystem.validateMissingName(parentDescriptor: context.parent, leaf: context.leaf)
        } catch WorkspaceAnchoredFileSystemError.changedIdentity {
            return .failed(.notCreated(.destinationExists))
        }
        try context.chain.validateNamespace()
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let raw = context.leaf.withCStringPreservingErrno {
            Darwin.openat(context.parent, $0, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, mode_t(0o666))
        }
        guard let fd = OwnedFD(taking: raw) else { return .failed(.notCreated(containedFailure(errno))) }

        let metadata: WorkspaceCoherentFileMetadata
        do {
            metadata = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: fd.rawValue)
        } catch {
            return .failed(indeterminateStaging(
                destination: context.destination, staging: context.staging,
                reason: creationFailure(for: error), artifact: nil
            ))
        }
        let artifact = WorkspacePreparedItemCreationArtifact(
            location: context.staging, expectation: .init(identity: metadata.identity, kind: .regularFile)
        )
        return syncAndVerifyStagedFile(
            descriptor: fd.rawValue, metadata: metadata, artifact: artifact, context: context, hooks: hooks
        )
    }

    private static func syncAndVerifyStagedFile(
        descriptor: Int32,
        metadata: WorkspaceCoherentFileMetadata,
        artifact: WorkspacePreparedItemCreationArtifact,
        context: StagedParentContext,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> StagingPreparation {
        do {
            try context.chain.validateNamespace()
            try WorkspaceAnchoredFileSystem.validateNameStillReferencesDescriptor(
                parentDescriptor: context.parent, leaf: context.leaf, metadata: metadata
            )
            guard DarwinFS.syncDescriptor(descriptor) == 0 else {
                throw WorkspaceAnchoredFileSystemError.durabilityFailed
            }
            try hooks.check(.syncCommittedDirectory)
            try WorkspaceAnchoredFileSystem.syncDirectory(context.parent)
            try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                parentDescriptor: context.parent, expectation: context.rootExpectation
            )
            try WorkspaceAnchoredFileSystem.validateNameStillReferencesDescriptor(
                parentDescriptor: context.parent, leaf: context.leaf, metadata: metadata
            )
            try context.chain.validateNamespace()
            guard try WorkspaceNoFollowItemInspector.inspectExact(at: context.staging) == artifact.expectation else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            return .prepared(.init(artifact: artifact, directoryPolicy: nil))
        } catch {
            return .failed(indeterminateStaging(
                destination: context.destination, staging: context.staging,
                reason: creationFailure(for: error), artifact: artifact
            ))
        }
    }

    static func prepareDirectoryArtifact(
        at staging: WorkspaceFileSystemLocation,
        destination: WorkspaceFileSystemLocation,
        hooks: WorkspaceItemCreationHooks
    ) -> StagingPreparation {
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: staging) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: staging, hooks: .production
                ) { chain, parent, leaf in
                    let context = StagedParentContext(
                        staging: staging, destination: destination, chain: chain,
                        parent: parent, leaf: leaf,
                        rootExpectation: staging.rootAuthority.directoryMutationExpectation
                    )
                    return try cloneAndVerifyStagedDirectory(context, hooks: hooks)
                }
            }
        } catch {
            return .failed(.notCreated(creationFailure(for: error)))
        }
    }

    private static func cloneAndVerifyStagedDirectory(
        _ context: StagedParentContext,
        hooks: WorkspaceItemCreationHooks
    ) throws -> StagingPreparation {
        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
            parentDescriptor: context.parent, expectation: context.rootExpectation
        )
        do {
            try WorkspaceAnchoredFileSystem.validateMissingName(parentDescriptor: context.parent, leaf: context.leaf)
        } catch WorkspaceAnchoredFileSystemError.changedIdentity {
            return .failed(.notCreated(.destinationExists))
        }
        try hooks.check(.createDirectory)
        try context.chain.validateNamespace()
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let cloneResult: WorkspaceDirectoryCloneResult
        do {
            cloneResult = try cloneEmptyDirectory(to: context.staging, hooks: hooks)
        } catch {
            return .failed(.notCreated(creationFailure(for: error)))
        }
        let fd: OwnedFD
        do {
            fd = try openContainedDirectory(at: context.staging)
        } catch {
            return .failed(indeterminateStaging(
                destination: context.destination, staging: context.staging,
                reason: creationFailure(for: error), artifact: nil
            ))
        }
        return captureAndSyncStagedDirectory(
            descriptor: fd.rawValue, cloneResult: cloneResult, context: context, hooks: hooks
        )
    }

    private static func captureAndSyncStagedDirectory(
        descriptor: Int32,
        cloneResult: WorkspaceDirectoryCloneResult,
        context: StagedParentContext,
        hooks: WorkspaceItemCreationHooks
    ) -> StagingPreparation {
        let artifact: WorkspacePreparedItemCreationArtifact
        let policy: WorkspaceDirectoryClonePolicy
        do {
            let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor)
            artifact = WorkspacePreparedItemCreationArtifact(
                location: context.staging, expectation: .init(identity: identity, kind: .directory)
            )
            policy = try WorkspaceDirectoryCloneSourceSupport.captureCreatedDirectoryPolicy(descriptor: descriptor)
        } catch {
            return .failed(indeterminateStaging(
                destination: context.destination, staging: context.staging,
                reason: creationFailure(for: error), artifact: nil
            ))
        }
        guard cloneResult.sourceRemainedExact else {
            return .failed(indeterminateStaging(
                destination: context.destination, staging: context.staging,
                reason: .namespaceChanged, artifact: artifact
            ))
        }
        do {
            try validateStagedDir(descriptor, artifact: artifact, policy: policy, context: context)
            try hooks.check(.syncCreatedDirectory)
            guard DarwinFS.syncDescriptor(descriptor) == 0 else {
                throw WorkspaceItemMutationFailure.durabilityFailed
            }
            hooks.emit(.willSyncParent)
            try hooks.check(.syncParent)
            try WorkspaceAnchoredFileSystem.syncDirectory(context.parent)
            try validateStagedDir(descriptor, artifact: artifact, policy: policy, context: context)
            return .prepared(.init(artifact: artifact, directoryPolicy: policy))
        } catch {
            return .failed(indeterminateStaging(
                destination: context.destination, staging: context.staging,
                reason: creationFailure(for: error), artifact: artifact
            ))
        }
    }

    private static func validateStagedDir(
        _ fd: Int32,
        artifact: WorkspacePreparedItemCreationArtifact,
        policy: WorkspaceDirectoryClonePolicy,
        context: StagedParentContext
    ) throws {
        try context.chain.validateNamespace()
        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
            parentDescriptor: context.parent, expectation: context.rootExpectation
        )
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd) == artifact.expectation.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try WorkspaceDirectoryCloneSourceSupport.validateCreatedDirectory(descriptor: fd, expecting: policy)
        guard let entry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                  parentDescriptor: context.parent, leaf: context.leaf
              ),
              entry.mutationExpectation == artifact.expectation
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    private static func cloneEmptyDirectory(
        to destination: WorkspaceFileSystemLocation,
        hooks: WorkspaceItemCreationHooks
    ) throws -> WorkspaceDirectoryCloneResult {
        let device = destination.rootAuthority.physicalIdentity.device
        let createSource: () throws -> WorkspaceDirectoryCloneSource = {
            try WorkspaceDirectoryCloneSourceSupport.makeUnlinkedSource(appropriateFor: destination, hooks: hooks)
        }
        let validateSource: (WorkspaceDirectoryCloneSource) throws -> Void = {
            try WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource($0, expectedDevice: device)
        }
        return try WorkspaceDirectoryCloneSourceRegistry.shared.withSource(
            for: device, create: createSource, validate: validateSource
        ) { source in
            try destination.rootAuthority.withRetainedRootDescriptor { rootFD in
                var st = stat()
                guard Darwin.fstat(rootFD, &st) == 0 else { throw WorkspaceItemMutationFailure.unreadable }
                guard DarwinFS.deviceID(st.st_dev) == device else { throw WorkspaceItemMutationFailure.crossDevice }
                hooks.emit(.willCloneDirectorySource(source.descriptor))
                try WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource(source, expectedDevice: device)
                let res = destination.relativePath.withCStringPreservingErrno {
                    Darwin.fclonefileat(source.descriptor, rootFD, $0, UInt32(CLONE_NOFOLLOW_ANY | CLONE_NOOWNERCOPY))
                }
                guard res == 0 else { throw containedFailure(errno) }
            }
            let exact = (try? WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource(
                source, expectedDevice: device
            )) != nil
            return WorkspaceDirectoryCloneResult(sourceRemainedExact: exact)
        }
    }

    static func openContainedDirectory(at location: WorkspaceFileSystemLocation) throws -> OwnedFD {
        try location.rootAuthority.withRetainedRootDescriptor { rootFD in
            let raw = location.relativePath.withCStringPreservingErrno {
                Darwin.openat(rootFD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            }
            guard let fd = OwnedFD(taking: raw) else { throw containedFailure(errno) }
            return fd
        }
    }
}
