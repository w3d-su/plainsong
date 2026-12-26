import Darwin
import Foundation

public enum WorkspaceAnchoredItemCreator {
    static func makeStagingLocation(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        excluding destination: WorkspaceFileSystemLocation
    ) throws -> WorkspaceFileSystemLocation {
        let rootExpectation = rootAuthority.directoryMutationExpectation
        for _ in 0 ..< 16 {
            let loc = try rootAuthority.location(relativePath: ".plainsong-create-\(UUID().uuidString.lowercased())")
            guard loc != destination else { continue }
            guard try WorkspaceNoFollowItemInspector.inspectParent(of: loc) == rootExpectation else {
                throw WorkspaceItemMutationFailure.destinationChanged
            }
            do {
                _ = try WorkspaceNoFollowItemInspector.inspectExact(at: loc)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return loc
            }
        }
        throw WorkspaceItemMutationFailure.destinationExists
    }

    static func createFile(
        at destination: WorkspaceFileSystemLocation,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WorkspaceItemCreationOutcome {
        do {
            let plan = try WorkspaceItemCreationPlan(
                kind: .file, destination: destination, parentExpectation: parentExpectation,
                stagingLocation: makeStagingLocation(rootAuthority: destination.rootAuthority, excluding: destination)
            )
            return createFile(using: plan, recordingCreatedArtifact: { _ in }, hooks: hooks)
        } catch {
            return .notCreated(creationFailure(for: error))
        }
    }

    static func createDirectory(
        at destination: WorkspaceFileSystemLocation,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation,
        hooks: WorkspaceItemCreationHooks = .production
    ) -> WorkspaceItemCreationOutcome {
        do {
            let plan = try WorkspaceItemCreationPlan(
                kind: .folder, destination: destination, parentExpectation: parentExpectation,
                stagingLocation: makeStagingLocation(rootAuthority: destination.rootAuthority, excluding: destination)
            )
            return createDirectory(using: plan, recordingCreatedArtifact: { _ in }, hooks: hooks)
        } catch {
            return .notCreated(creationFailure(for: error))
        }
    }

    static func createFile(
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: @escaping (WorkspacePreparedItemCreationArtifact) throws -> Void = { _ in },
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WorkspaceItemCreationOutcome {
        guard let staging = validStagingLocation(for: plan, kind: .file) else { return .notCreated(.invalidName) }
        switch prepareFileArtifact(at: staging, destination: plan.destination, hooks: hooks) {
        case let .failed(outcome): return outcome
        case let .prepared(prepared):
            let spec = PublicationSpec(
                recordingCreatedArtifact: recordingCreatedArtifact,
                mutationHooks: filePublicationHooks(hooks),
                preparingCommit: { _ in () },
                terminalValidation: {
                    hooks.emit(.postflight)
                    try validatePublishedFile(prepared.artifact, plan: plan)
                }
            )
            return publish(prepared, using: plan, spec: spec)
        }
    }

    static func createDirectory(
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: @escaping (WorkspacePreparedItemCreationArtifact) throws -> Void = { _ in },
        hooks: WorkspaceItemCreationHooks = .production
    ) -> WorkspaceItemCreationOutcome {
        guard let staging = validStagingLocation(for: plan, kind: .folder) else { return .notCreated(.invalidName) }
        switch prepareDirectoryArtifact(at: staging, destination: plan.destination, hooks: hooks) {
        case let .failed(outcome): return outcome
        case let .prepared(prepared):
            let spec = PublicationSpec(
                recordingCreatedArtifact: recordingCreatedArtifact,
                mutationHooks: directoryPublicationHooks(hooks),
                preparingCommit: { _ in hooks.emit(.didCreate) },
                terminalValidation: {
                    hooks.emit(.postflight)
                    try validatePublishedDirectory(prepared, plan: plan)
                }
            )
            return publish(prepared, using: plan, spec: spec)
        }
    }
}

extension WorkspaceAnchoredItemCreator {
    struct PreparedArtifact {
        let artifact: WorkspacePreparedItemCreationArtifact
        let directoryPolicy: WorkspaceDirectoryClonePolicy?
    }

    enum StagingPreparation { case prepared(PreparedArtifact), failed(WorkspaceItemCreationOutcome) }

    private struct PublicationSpec<Prepared> {
        let recordingCreatedArtifact: (WorkspacePreparedItemCreationArtifact) throws -> Void
        let mutationHooks: WorkspaceItemMutationHooks
        let preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
        let terminalValidation: () throws -> Void
    }

    private static func validStagingLocation(
        for plan: WorkspaceItemCreationPlan,
        kind: WorkspaceItemCreationPlanKind
    ) -> WorkspaceFileSystemLocation? {
        guard plan.kind == kind, let staging = plan.stagingLocation,
              staging.rootAuthority == plan.destination.rootAuthority, staging != plan.destination,
              !staging.relativePath.isEmpty, !staging.relativePath.containsPathSeparator,
              staging.relativePath.hasPrefix(".plainsong-create-")
        else { return nil }
        return staging
    }

    private static func publish(
        _ prepared: PreparedArtifact,
        using plan: WorkspaceItemCreationPlan,
        spec: PublicationSpec<some Any>
    ) -> WorkspaceItemCreationOutcome {
        do { try spec.recordingCreatedArtifact(prepared.artifact) } catch {
            return indeterminatePrepared(prepared.artifact, plan: plan, reason: .commitPreparationFailed, actual: nil)
        }
        let outcome = WorkspaceAnchoredItemMutator.relocate(
            prepared.artifact.location, to: plan.destination, expecting: prepared.artifact.expectation,
            sourceParentExpectation: prepared.artifact.location.rootAuthority.directoryMutationExpectation,
            destinationParentExpectation: plan.parentExpectation,
            preparingCommit: spec.preparingCommit,
            hooks: spec.mutationHooks
        )
        switch outcome {
        case let .notMoved(reason):
            return indeterminatePrepared(prepared.artifact, plan: plan, reason: reason, actual: nil)
        case let .movedButIndeterminate(indet):
            let proven = indet.actualMovedExpectation ?? (
                (try? WorkspaceNoFollowItemInspector.inspectExact(at: plan.destination)) == prepared.artifact
                    .expectation
                    ? prepared.artifact.expectation
                    : nil
            )
            return indeterminatePrepared(prepared.artifact, plan: plan, reason: indet.reason, actual: proven)
        case .movedAndDurable:
            do {
                try spec.terminalValidation()
                return .createdAndDurable(.init(location: plan.destination, expectation: prepared.artifact.expectation))
            } catch {
                return indeterminatePrepared(
                    prepared.artifact,
                    plan: plan,
                    reason: creationFailure(for: error),
                    actual: prepared.artifact.expectation
                )
            }
        }
    }

    private static func validatePublishedFile(
        _ artifact: WorkspacePreparedItemCreationArtifact,
        plan: WorkspaceItemCreationPlan
    ) throws {
        guard try WorkspaceNoFollowItemInspector.inspectParent(of: plan.destination) == plan.parentExpectation,
              try WorkspaceNoFollowItemInspector.inspectExact(at: plan.destination) == artifact.expectation,
              try WorkspaceNoFollowItemInspector.inspectParent(of: plan.destination) == plan.parentExpectation
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    private static func validatePublishedDirectory(
        _ prepared: PreparedArtifact,
        plan: WorkspaceItemCreationPlan
    ) throws {
        guard let policy = prepared.directoryPolicy else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        try validatePublishedFile(prepared.artifact, plan: plan)
        let fd = try openContainedDirectory(at: plan.destination)
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue)
            == prepared.artifact.expectation.identity
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        let published = try WorkspaceDirectoryCloneSourceSupport.captureCreatedDirectoryPolicy(descriptor: fd.rawValue)
        guard published.extendedAttributes == policy.extendedAttributes else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try validatePublishedFile(prepared.artifact, plan: plan)
    }

    static func indeterminateStaging(
        destination: WorkspaceFileSystemLocation, staging: WorkspaceFileSystemLocation,
        reason: WorkspaceItemMutationFailure, artifact: WorkspacePreparedItemCreationArtifact?
    ) -> WorkspaceItemCreationOutcome {
        let state = stagingState(at: staging, expecting: artifact?.expectation)
        return .creationStateIndeterminate(.init(
            destination: destination, reason: reason, recoveryState: state.0,
            createdExpectation: artifact?.expectation, recoveryExpectation: state.1, publicationSource: staging
        ))
    }

    private static func indeterminatePrepared(
        _ artifact: WorkspacePreparedItemCreationArtifact, plan: WorkspaceItemCreationPlan,
        reason: WorkspaceItemMutationFailure, actual: WorkspaceItemMutationExpectation?
    ) -> WorkspaceItemCreationOutcome {
        let state = stagingState(at: artifact.location, expecting: artifact.expectation)
        return .creationStateIndeterminate(.init(
            destination: plan.destination, reason: reason, recoveryState: state.0,
            createdExpectation: artifact.expectation,
            recoveryExpectation: state.1, publicationSource: artifact.location, actualPublishedExpectation: actual
        ))
    }

    private static func stagingState(
        at loc: WorkspaceFileSystemLocation, expecting exp: WorkspaceItemMutationExpectation?
    ) -> (WorkspaceItemCreationRecoveryState, WorkspaceItemMutationExpectation?) {
        do {
            let actual = try WorkspaceNoFollowItemInspector.inspectExact(at: loc)
            return actual == exp ? (.retained(loc), exp) : (.unknown, nil)
        } catch WorkspaceAnchoredFileSystemError.missing {
            return (.none, nil)
        } catch {
            return (.unknown, nil)
        }
    }

    private static func filePublicationHooks(_ hooks: WorkspaceAnchoredFileSystem.Hooks) -> WorkspaceItemMutationHooks {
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
                do { try hooks.check(call); return nil } catch { return creationFailure(for: error) }
            }
        )
    }

    private static func directoryPublicationHooks(_ hooks: WorkspaceItemCreationHooks) -> WorkspaceItemMutationHooks {
        WorkspaceItemMutationHooks(eventHandler: {
            switch $0 {
            case .willRename: hooks.emit(.willCreate)
            case .didRename: hooks.emit(.didCreateName)
            case .willSyncDestinationParent: hooks.emit(.willSyncParent)
            default: break
            }
        })
    }

    static func containedFailure(_ code: Int32) -> WorkspaceItemMutationFailure {
        switch code {
        case EEXIST, ENOTEMPTY: .destinationExists
        case ENOENT, ENOTDIR, ELOOP: .destinationChanged
        case EXDEV: .crossDevice
        default: .unreadable
        }
    }

    static func creationFailure(for error: Error) -> WorkspaceItemMutationFailure {
        if let failure = error as? WorkspaceItemMutationFailure { return failure }
        guard let anchored = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch anchored {
        case .missing, .symbolicLink, .notRegularFile, .namespaceChanged, .unstable: .destinationChanged
        case .changedIdentity: .destinationExists
        case .durabilityFailed: .durabilityFailed
        case .cleanupFailed: .rollbackFailed
        case .cancelled: .cancelled
        default: .unreadable
        }
    }
}
