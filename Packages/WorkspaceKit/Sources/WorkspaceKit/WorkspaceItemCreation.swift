import Darwin
import Foundation

enum WorkspaceItemCreationEvent: Equatable {
    case willCreate, didCreateName, didCreate, willSyncParent, postflight
    case willUnlinkDirectorySource(Int32, URL), willRemoveVerifiedDirectorySource(Int32, URL),
         willCloneDirectorySource(Int32), didCloneDirectorySource
}

enum WorkspaceItemCreationInjectedCall: Hashable { case createDirectory, syncCreatedDirectory, syncParent }

struct WorkspaceItemCreationHooks {
    static let production = WorkspaceItemCreationHooks()
    var eventHandler: (@Sendable (WorkspaceItemCreationEvent) -> Void)?
    var injectedFailure: (@Sendable (WorkspaceItemCreationInjectedCall) -> WorkspaceItemMutationFailure?)?

    func emit(_ event: WorkspaceItemCreationEvent) {
        eventHandler?(event)
    }

    func check(_ call: WorkspaceItemCreationInjectedCall) throws {
        if let fail = injectedFailure?(call) { throw fail }
    }
}

public enum WorkspaceAnchoredItemCreator {
    static func makeStagingLocation(
        rootAuthority: WorkspaceFileSystemRootAuthority, excluding destination: WorkspaceFileSystemLocation
    ) throws -> WorkspaceFileSystemLocation {
        try WorkspaceStagingLocationFactory.makeUniqueRootStagingLocation(
            rootAuthority: rootAuthority, prefix: ".plainsong-create-", excluding: destination, exactCheck: true
        )
    }

    static func createFile(
        at destination: WorkspaceFileSystemLocation,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WorkspaceItemCreationOutcome {
        makePlanAndRun(kind: .file, destination: destination, parentExpectation: parentExpectation) {
            createFile(using: $0, hooks: hooks)
        }
    }

    static func createDirectory(
        at destination: WorkspaceFileSystemLocation,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation,
        hooks: WorkspaceItemCreationHooks = .production
    ) -> WorkspaceItemCreationOutcome {
        makePlanAndRun(kind: .folder, destination: destination, parentExpectation: parentExpectation) {
            createDirectory(using: $0, hooks: hooks)
        }
    }

    static func createFile(
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: @escaping (WorkspacePreparedItemCreationArtifact) throws -> Void = { _ in },
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WorkspaceItemCreationOutcome {
        guard let runner = CreationRunner(plan: plan, kind: .file) else { return .notCreated(.invalidName) }
        return runner.runFile(record: recordingCreatedArtifact, hooks: hooks)
    }

    static func createDirectory(
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: @escaping (WorkspacePreparedItemCreationArtifact) throws -> Void = { _ in },
        hooks: WorkspaceItemCreationHooks = .production
    ) -> WorkspaceItemCreationOutcome {
        guard let runner = CreationRunner(plan: plan, kind: .folder) else { return .notCreated(.invalidName) }
        return runner.runDirectory(record: recordingCreatedArtifact, hooks: hooks)
    }

    private static func makePlanAndRun(
        kind: WorkspaceItemCreationPlanKind, destination: WorkspaceFileSystemLocation,
        parentExpectation: WorkspaceItemMutationExpectation,
        _ run: (WorkspaceItemCreationPlan) -> WorkspaceItemCreationOutcome
    ) -> WorkspaceItemCreationOutcome {
        do {
            let staging = try makeStagingLocation(rootAuthority: destination.rootAuthority, excluding: destination)
            return run(.init(
                kind: kind,
                destination: destination,
                parentExpectation: parentExpectation,
                stagingLocation: staging
            ))
        } catch { return .notCreated(CreationRunner.creationFailure(error)) }
    }
}

private struct CreationRunner {
    struct FailedOutcome: Error { let outcome: WorkspaceItemCreationOutcome }
    let plan: WorkspaceItemCreationPlan
    let staging: WorkspaceFileSystemLocation

    init?(plan: WorkspaceItemCreationPlan, kind: WorkspaceItemCreationPlanKind) {
        guard plan.kind == kind, let staging = plan.stagingLocation,
              staging.rootAuthority == plan.destination.rootAuthority, staging != plan.destination,
              !staging.relativePath.isEmpty, !staging.relativePath.containsPathSeparator,
              staging.relativePath.hasPrefix(".plainsong-create-")
        else { return nil }
        self.plan = plan
        self.staging = staging
    }

    static func creationFailure(_ error: Error) -> WorkspaceItemMutationFailure {
        if error is WorkspaceFileOperationError { return .invalidName }
        return .from(error, missingAs: .destinationChanged, changedIdentityAs: .destinationExists,
                     namespaceAs: .destinationChanged, cleanupFailedAs: .rollbackFailed)
    }

    func runFile(
        record: (WorkspacePreparedItemCreationArtifact) throws -> Void, hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> WorkspaceItemCreationOutcome {
        let prepared: WorkspacePreparedItemCreationArtifact
        switch prepareFile(hooks) {
        case let .failure(fail): return fail.outcome
        case let .success(val): prepared = val
        }
        return publish(
            prepared, record: record, hooks: Self.fileMutationHooks(hooks), prepareCommit: { _ in () },
            validate: {
                hooks.emit(.postflight)
                try validatePublishedFile(prepared)
            }
        )
    }

    private static func fileMutationHooks(_ hooks: WorkspaceAnchoredFileSystem.Hooks) -> WorkspaceItemMutationHooks {
        WorkspaceItemMutationHooks(
            eventHandler: {
                if $0 == .willRename { hooks.emit(.willCommit(.exclusiveCreate)) }
                if $0 == .didRename { hooks.emit(.didCommit(.exclusiveCreate)) }
            },
            injectedFailure: { event in
                let call: WorkspaceAnchoredFileSystem.InjectedCall? = switch event {
                case .willRename: .renameExclusive
                case .willPrepareCommit: .afterRenameExclusive
                case .willSyncDestinationParent: .syncCommittedDirectory
                case .willSyncSourceParent: .syncCleanupDirectory
                case .didRename: nil
                }
                guard let call else { return nil }
                do {
                    try hooks.check(call)
                    return nil
                } catch { return creationFailure(error) }
            }
        )
    }

    func runDirectory(
        record: (WorkspacePreparedItemCreationArtifact) throws -> Void, hooks: WorkspaceItemCreationHooks
    ) -> WorkspaceItemCreationOutcome {
        let artifact: WorkspacePreparedItemCreationArtifact
        let policy: WorkspaceDirectoryClonePolicy
        switch prepareDirectory(hooks) {
        case let .failure(fail): return fail.outcome
        case let .success(val): (artifact, policy) = val
        }
        let mHooks = WorkspaceItemMutationHooks(eventHandler: {
            switch $0 {
            case .willRename: hooks.emit(.willCreate)
            case .didRename: hooks.emit(.didCreateName)
            case .willSyncDestinationParent: hooks.emit(.willSyncParent)
            default: break
            }
        })
        return publish(
            artifact, record: record, hooks: mHooks, prepareCommit: { _ in hooks.emit(.didCreate) },
            validate: {
                hooks.emit(.postflight)
                try validatePublishedFile(artifact)
                let fd = try openContainedDirectory(plan.destination)
                guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue)
                    == artifact.expectation.identity,
                    try WorkspaceDirectoryCloneSourceSupport.captureCreatedDirectoryPolicy(descriptor: fd.rawValue)
                        .extendedAttributes == policy.extendedAttributes
                else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
                try validatePublishedFile(artifact)
            }
        )
    }
}

private extension CreationRunner {
    private func publish(
        _ artifact: WorkspacePreparedItemCreationArtifact,
        record: (WorkspacePreparedItemCreationArtifact) throws -> Void,
        hooks: WorkspaceItemMutationHooks,
        prepareCommit: (WorkspaceItemRelocation) throws -> Void,
        validate: () throws -> Void
    ) -> WorkspaceItemCreationOutcome {
        do { try record(artifact) } catch { return indeterminate(.commitPreparationFailed, artifact) }
        switch WorkspaceAnchoredItemMutator.relocate(
            artifact.location, to: plan.destination, expecting: artifact.expectation,
            sourceParentExpectation: artifact.location.rootAuthority.directoryMutationExpectation,
            destinationParentExpectation: plan.parentExpectation, preparingCommit: prepareCommit, hooks: hooks
        ) {
        case let .notMoved(reason): return indeterminate(reason, artifact)
        case let .movedButIndeterminate(indet):
            let proven = indet.actualMovedExpectation ?? (
                (try? WorkspaceNoFollowItemInspector.inspectExact(at: plan.destination)) == artifact.expectation
                    ? artifact.expectation
                    : nil
            )
            return indeterminate(indet.reason, artifact, actual: proven)
        case .movedAndDurable:
            do {
                try validate()
                return .createdAndDurable(.init(location: plan.destination, expectation: artifact.expectation))
            } catch { return indeterminate(Self.creationFailure(error), artifact, actual: artifact.expectation) }
        }
    }

    private func withStagedParent<T>(
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production,
        _ body: (WorkspaceAnchoredFileSystem.DirectoryDescriptorChain, Int32, String,
                 WorkspaceItemMutationExpectation) throws -> Result<
            T,
            FailedOutcome
        >
    ) -> Result<T, FailedOutcome> {
        do {
            return try WorkspaceAnchoredFileSystem.withScopedParent(at: staging, hooks: hooks) { chain, parent, leaf in
                let rootExp = staging.rootAuthority.directoryMutationExpectation
                try WorkspaceAnchoredFileSystem.validateDirectoryExpectation(parent, rootExp)
                try WorkspaceNoFollowItemInspector.requireStagingAccess(
                    plan.kind == .folder ? .directory : .regularFile, at: plan.destination, rootDescriptor: parent
                )
                do {
                    try WorkspaceAnchoredFileSystem.validateMissing(parent, leaf)
                } catch WorkspaceAnchoredFileSystemError.changedIdentity {
                    return .failure(.init(outcome: .notCreated(.destinationExists)))
                }
                return try body(chain, parent, leaf, rootExp)
            }
        } catch { return .failure(.init(outcome: .notCreated(Self.creationFailure(error)))) }
    }

    private func prepareFile(_ hooks: WorkspaceAnchoredFileSystem
        .Hooks) -> Result<WorkspacePreparedItemCreationArtifact, FailedOutcome>
    {
        withStagedParent(hooks: hooks) { chain, parent, leaf, rootExp in
            try chain.validateNamespace()
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let raw = DarwinFS.openat(
                parent,
                leaf,
                flags: O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY,
                mode: 0o666
            )
            guard let fd = OwnedFD(taking: raw) else {
                return .failure(.init(outcome: .notCreated(.fromErrno(errno, missingAs: .destinationChanged))))
            }
            var artifact: WorkspacePreparedItemCreationArtifact?
            do {
                let meta = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: fd.rawValue)
                let created = WorkspacePreparedItemCreationArtifact(
                    location: staging,
                    expectation: .init(identity: meta.identity, kind: .regularFile)
                )
                artifact = created
                try chain.validateNamespace()
                try WorkspaceAnchoredFileSystem.validateLeaf(parent, leaf, meta)
                guard DarwinFS.syncDescriptor(fd.rawValue) == 0
                else { throw WorkspaceAnchoredFileSystemError.durabilityFailed }
                try hooks.check(.syncCommittedDirectory)
                try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                try WorkspaceAnchoredFileSystem.validateDirectoryExpectation(parent, rootExp)
                try WorkspaceAnchoredFileSystem.validateLeaf(parent, leaf, meta)
                try chain.validateNamespace()
                guard try WorkspaceNoFollowItemInspector.inspectExact(at: staging) == created.expectation else {
                    throw WorkspaceAnchoredFileSystemError.namespaceChanged
                }
                return .success(created)
            } catch { return .failure(.init(outcome: indeterminate(Self.creationFailure(error), artifact))) }
        }
    }

    private func prepareDirectory(
        _ hooks: WorkspaceItemCreationHooks
    ) -> Result<(WorkspacePreparedItemCreationArtifact, WorkspaceDirectoryClonePolicy), FailedOutcome> {
        withStagedParent { chain, parent, leaf, rootExp in
            try hooks.check(.createDirectory)
            try chain.validateNamespace()
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let cloneResult: WorkspaceDirectoryCloneResult
            do { cloneResult = try cloneEmptyDirectory(hooks) } catch {
                return .failure(.init(outcome: .notCreated(Self.creationFailure(error))))
            }
            hooks.emit(.didCloneDirectorySource)
            var artifact: WorkspacePreparedItemCreationArtifact?
            do {
                let fd = try openContainedDirectory(staging)
                let id = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue)
                let created = WorkspacePreparedItemCreationArtifact(
                    location: staging,
                    expectation: .init(identity: id, kind: .directory)
                )
                // Only a folder that looks like the clone is ours. Another program's folder at this name is not.
                let policy = try WorkspaceDirectoryCloneSourceSupport
                    .captureCreatedDirectoryPolicy(descriptor: fd.rawValue)
                artifact = created
                guard cloneResult.sourceRemainedExact else { throw WorkspaceItemMutationFailure.namespaceChanged }
                func check() throws {
                    try chain.validateNamespace()
                    try WorkspaceAnchoredFileSystem.validateDirectoryExpectation(
                        parent,
                        rootExp
                    )
                    guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue) == id else {
                        throw WorkspaceAnchoredFileSystemError.namespaceChanged
                    }
                    try WorkspaceDirectoryCloneSourceSupport.validateCreatedDirectory(
                        descriptor: fd.rawValue,
                        expecting: policy
                    )
                    guard let entry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                              parentDescriptor: parent,
                              leaf: leaf
                          ),
                          entry.mutationExpectation == created.expectation
                    else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
                }
                try check()
                try hooks.check(.syncCreatedDirectory)
                guard DarwinFS.syncDescriptor(fd.rawValue) == 0
                else { throw WorkspaceItemMutationFailure.durabilityFailed }
                hooks.emit(.willSyncParent)
                try hooks.check(.syncParent)
                try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                try check()
                return .success((created, policy))
            } catch { return .failure(.init(outcome: indeterminate(Self.creationFailure(error), artifact))) }
        }
    }

    private func cloneEmptyDirectory(_ hooks: WorkspaceItemCreationHooks) throws -> WorkspaceDirectoryCloneResult {
        let device = staging.rootAuthority.physicalIdentity.device
        return try WorkspaceDirectoryCloneSourceRegistry.shared.withSource(
            for: device,
            create: {
                try WorkspaceDirectoryCloneSourceSupport.makeUnlinkedSource(appropriateFor: staging, hooks: hooks)
            },
            validate: { try WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource($0, expectedDevice: device) },
            body: { source in
                try staging.rootAuthority.withRetainedRootDescriptor { rootFD in
                    guard let st = DarwinFS.fstat(rootFD) else { throw WorkspaceItemMutationFailure.unreadable }
                    guard DarwinFS.deviceID(st.st_dev) == device else { throw WorkspaceItemMutationFailure.crossDevice }
                    hooks.emit(.willCloneDirectorySource(source.descriptor))
                    try WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource(source, expectedDevice: device)
                    let res = staging.relativePath.withCStringPreservingErrno {
                        Darwin.fclonefileat(
                            source.descriptor,
                            rootFD,
                            $0,
                            UInt32(CLONE_NOFOLLOW_ANY | CLONE_NOOWNERCOPY)
                        )
                    }
                    guard res == 0 else { throw WorkspaceItemMutationFailure.fromErrno(
                        errno,
                        missingAs: .destinationChanged
                    ) }
                }
                let exact = (try? WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource(
                    source,
                    expectedDevice: device
                )) != nil
                return WorkspaceDirectoryCloneResult(sourceRemainedExact: exact)
            }
        )
    }

    private func openContainedDirectory(_ loc: WorkspaceFileSystemLocation) throws -> OwnedFD {
        try loc.rootAuthority.withRetainedRootDescriptor { rootFD in
            guard let fd = OwnedFD(taking: DarwinFS.openat(
                rootFD, loc.relativePath, flags: O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
            )) else { throw WorkspaceItemMutationFailure.fromErrno(errno, missingAs: .destinationChanged) }
            return fd
        }
    }

    private func validatePublishedFile(_ artifact: WorkspacePreparedItemCreationArtifact) throws {
        guard try WorkspaceNoFollowItemInspector.inspectParent(of: plan.destination) == plan.parentExpectation,
              try WorkspaceNoFollowItemInspector.inspectExact(at: plan.destination) == artifact.expectation,
              try WorkspaceNoFollowItemInspector.inspectParent(of: plan.destination) == plan.parentExpectation
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    private func indeterminate(
        _ reason: WorkspaceItemMutationFailure, _ artifact: WorkspacePreparedItemCreationArtifact?,
        actual: WorkspaceItemMutationExpectation? = nil
    ) -> WorkspaceItemCreationOutcome {
        let state: (WorkspaceItemCreationRecoveryState, WorkspaceItemMutationExpectation?) = {
            do {
                let inspected = try WorkspaceNoFollowItemInspector.inspectExact(at: staging)
                return inspected == artifact?.expectation ? (.retained(staging), artifact?.expectation) : (
                    .unknown,
                    nil
                )
            } catch WorkspaceAnchoredFileSystemError.missing { return (.none, nil) } catch { return (.unknown, nil) }
        }()
        return .creationStateIndeterminate(.init(
            destination: plan.destination, reason: reason, recoveryState: state.0,
            createdExpectation: artifact?.expectation, recoveryExpectation: state.1,
            publicationSource: staging, actualPublishedExpectation: actual
        ))
    }
}
