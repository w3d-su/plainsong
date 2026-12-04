import Darwin
import Foundation

public enum WorkspaceTrashStagingCleanupState: Sendable, Equatable {
    case notCreated
    case removed
    case removalIndeterminate(WorkspaceFileSystemLocation)
}

public struct WorkspaceNotTrashedItem: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public let reason: WorkspaceItemMutationFailure
    public let stagingCleanupState: WorkspaceTrashStagingCleanupState

    public init(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        stagingCleanupState: WorkspaceTrashStagingCleanupState
    ) {
        self.source = source
        self.expectation = expectation
        self.reason = reason
        self.stagingCleanupState = stagingCleanupState
    }
}

public struct WorkspaceTrashedItem: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public let trashURL: URL
    public let stagingCleanupState: WorkspaceTrashStagingCleanupState

    public init(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        trashURL: URL,
        stagingCleanupState: WorkspaceTrashStagingCleanupState
    ) {
        self.source = source
        self.expectation = expectation
        self.trashURL = trashURL
        self.stagingCleanupState = stagingCleanupState
    }
}

public struct WorkspaceIndeterminateItemTrash: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public let reason: WorkspaceItemMutationFailure
    public let recoveryLocation: WorkspaceFileSystemLocation?
    public let reportedTrashURL: URL?
    public let stagingCleanupState: WorkspaceTrashStagingCleanupState
    public let actualStagedExpectation: WorkspaceItemMutationExpectation?

    public init(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        recoveryLocation: WorkspaceFileSystemLocation?,
        reportedTrashURL: URL?,
        stagingCleanupState: WorkspaceTrashStagingCleanupState,
        actualStagedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        self.source = source
        self.expectation = expectation
        self.reason = reason
        self.recoveryLocation = recoveryLocation
        self.reportedTrashURL = reportedTrashURL
        self.stagingCleanupState = stagingCleanupState
        self.actualStagedExpectation = actualStagedExpectation
    }
}

public enum WorkspaceItemTrashOutcome: Sendable, Equatable {
    case notTrashed(WorkspaceNotTrashedItem)
    case trashed(WorkspaceTrashedItem)
    case trashStateIndeterminate(WorkspaceIndeterminateItemTrash)
}

public enum WorkspaceAnchoredItemTrasher {
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    public static func trash(
        _ source: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        stagingPlan: WorkspaceItemTrashStagingPlan,
        recycler: any WorkspaceItemRecycling
    ) async -> WorkspaceItemTrashOutcome {
        let securityScope = SecurityScopedAccess.startAccessing(source.securityScopedURL)
        defer { securityScope.stop() }

        let recycleRequest: WorkspaceItemRecycleRequest
        do {
            recycleRequest = try prepareRecycleRequest(
                source: source,
                expectation: expectation,
                stagingPlan: stagingPlan
            )
        } catch {
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: failure(for: error),
                cleanupState: .notCreated
            )
        }

        let staging: Staging
        let stagingDirectoryExpectation: WorkspaceItemMutationExpectation
        switch createStagingDirectory(for: stagingPlan) {
        case let .created(directoryExpectation):
            staging = Staging(plan: stagingPlan, directoryExpectation: directoryExpectation)
            stagingDirectoryExpectation = directoryExpectation
        case let .notCreated(reason):
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: reason,
                cleanupState: .notCreated
            )
        case let .createdButUnproven(directoryExpectation, reason):
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: reason,
                cleanupState: Staging(
                    plan: stagingPlan,
                    directoryExpectation: directoryExpectation
                ).removeDirectory()
            )
        case let .createdButUnidentified(cleanupState, reason):
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: reason,
                cleanupState: cleanupState
            )
        }
        let stagedLocation = staging.stagedLocation

        let stageOutcome = WorkspaceAnchoredItemMutator.relocate(
            source,
            to: stagedLocation,
            expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: stagingDirectoryExpectation,
            preparingCommit: { relocation in
                guard try WorkspaceNoFollowItemInspector.inspect(at: relocation.destination) == expectation else {
                    throw WorkspaceItemMutationFailure.sourceChanged
                }
            }
        )
        switch stageOutcome {
        case let .notMoved(reason):
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: reason,
                cleanupState: staging.removeDirectory()
            )
        case let .movedButIndeterminate(indeterminate):
            return reconcileIndeterminateStagingMove(
                source: source,
                staging: staging,
                expectation: expectation,
                sourceParentExpectation: sourceParentExpectation,
                reason: indeterminate.reason,
                actualStagedExpectation: indeterminate.actualMovedExpectation
            )
        case .movedAndDurable:
            break
        }

        let stagedRecycleRequest = recycleRequest.retargeted(to: stagedLocation.fileURL)
        let mapping: [UUID: URL]
        do {
            mapping = try await recycler.recycle([stagedRecycleRequest])
        } catch {
            return reconcileFailedRecyclerHandoff(
                source: source,
                staging: staging,
                expectation: expectation,
                reason: .recyclerFailed
            )
        }

        guard let reportedTrashURL = mapping[stagedRecycleRequest.id] else {
            return reconcileUnprovenRecyclerResult(
                source: source,
                staging: staging,
                expectation: expectation,
                reportedTrashURL: nil
            )
        }
        guard noFollowExpectation(at: reportedTrashURL) == expectation,
              retainedState(at: stagedLocation, expecting: expectation) == .missing,
              retainedState(at: source, expecting: expectation) == .missing
        else {
            return reconcileUnprovenRecyclerResult(
                source: source,
                staging: staging,
                expectation: expectation,
                reportedTrashURL: reportedTrashURL
            )
        }

        return .trashed(.init(
            source: source,
            expectation: expectation,
            trashURL: reportedTrashURL,
            stagingCleanupState: staging.removeDirectory()
        ))
    }
}

private extension WorkspaceAnchoredItemTrasher {
    /// The staging directory this attempt created, with the identity captured right after
    /// `mkdirat`.
    struct Staging {
        let plan: WorkspaceItemTrashStagingPlan
        let directoryExpectation: WorkspaceItemMutationExpectation

        var stagedLocation: WorkspaceFileSystemLocation {
            plan.stagingLocation
        }

        func removeDirectory() -> WorkspaceTrashStagingCleanupState {
            WorkspaceAnchoredItemTrasher.removeStagingDirectory(
                plan.stagingDirectoryLocation,
                stagedLocation: plan.stagingLocation,
                rootParentExpectation: plan.rootParentExpectation,
                expecting: directoryExpectation
            )
        }
    }

    static func prepareRecycleRequest(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        stagingPlan: WorkspaceItemTrashStagingPlan
    ) throws -> WorkspaceItemRecycleRequest {
        try validate(
            stagingPlan: stagingPlan,
            for: source
        )
        guard retainedState(at: source, expecting: expectation) == .expected else {
            throw WorkspaceItemMutationFailure.sourceChanged
        }
        let request = try WorkspaceItemRecycleRequest(fileURL: source.fileURL)
        guard try noFollowExpectation(at: request.resolvedFileURL()) == expectation,
              retainedState(at: source, expecting: expectation) == .expected
        else {
            throw WorkspaceItemMutationFailure.sourceChanged
        }
        return request
    }

    static func notTrashed(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        cleanupState: WorkspaceTrashStagingCleanupState
    ) -> WorkspaceItemTrashOutcome {
        .notTrashed(.init(
            source: source,
            expectation: expectation,
            reason: reason,
            stagingCleanupState: cleanupState
        ))
    }

    static func reconcileFailedRecyclerHandoff(
        source: WorkspaceFileSystemLocation,
        staging: Staging,
        expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure
    ) -> WorkspaceItemTrashOutcome {
        let stagedLocation = staging.stagedLocation
        let sourceState = retainedState(at: source, expecting: expectation)
        let stagedState = retainedState(at: stagedLocation, expecting: expectation)
        if sourceState == .expected, stagedState == .missing {
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: reason,
                cleanupState: staging.removeDirectory()
            )
        }
        let recoveryLocation = provenLocation(
            expectation: expectation,
            candidates: [source, stagedLocation]
        )
        return .trashStateIndeterminate(.init(
            source: source,
            expectation: expectation,
            reason: reason,
            recoveryLocation: recoveryLocation,
            reportedTrashURL: nil,
            stagingCleanupState: indeterminateCleanupState(
                staging: staging,
                recoveryLocation: recoveryLocation
            ),
            actualStagedExpectation: unexpectedExpectation(
                at: stagedLocation,
                expected: expectation
            )
        ))
    }

    static func reconcileUnprovenRecyclerResult(
        source: WorkspaceFileSystemLocation,
        staging: Staging,
        expectation: WorkspaceItemMutationExpectation,
        reportedTrashURL: URL?
    ) -> WorkspaceItemTrashOutcome {
        let stagedLocation = staging.stagedLocation
        if retainedState(at: stagedLocation, expecting: expectation) == .expected {
            return reconcileFailedRecyclerHandoff(
                source: source,
                staging: staging,
                expectation: expectation,
                reason: .sourceChanged
            )
        }
        let recoveryLocation = provenLocation(
            expectation: expectation,
            candidates: [source, stagedLocation]
        )
        return .trashStateIndeterminate(.init(
            source: source,
            expectation: expectation,
            reason: .sourceChanged,
            recoveryLocation: recoveryLocation,
            reportedTrashURL: reportedTrashURL,
            stagingCleanupState: indeterminateCleanupState(
                staging: staging,
                recoveryLocation: recoveryLocation
            ),
            actualStagedExpectation: unexpectedExpectation(
                at: stagedLocation,
                expected: expectation
            )
        ))
    }

    static func provenLocation(
        expectation: WorkspaceItemMutationExpectation,
        candidates: [WorkspaceFileSystemLocation]
    ) -> WorkspaceFileSystemLocation? {
        candidates.first { candidate in
            retainedState(at: candidate, expecting: expectation) == .expected
        }
    }

    static func retainedState(
        at location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> RetainedExpectationState {
        do {
            return try WorkspaceNoFollowItemInspector.inspect(at: location) == expectation
                ? .expected
                : .mismatch
        } catch WorkspaceAnchoredFileSystemError.missing {
            return .missing
        } catch {
            return .mismatch
        }
    }

    static func reconcileIndeterminateStagingMove(
        source: WorkspaceFileSystemLocation,
        staging: Staging,
        expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        actualStagedExpectation: WorkspaceItemMutationExpectation?
    ) -> WorkspaceItemTrashOutcome {
        let stagedLocation = staging.stagedLocation
        let sourceState = retainedState(at: source, expecting: expectation)
        let stagedState = retainedState(at: stagedLocation, expecting: expectation)
        if sourceState == .expected,
           parentExpectation(at: source) == sourceParentExpectation,
           stagedState == .missing
        {
            return notTrashed(
                source: source,
                expectation: expectation,
                reason: reason,
                cleanupState: staging.removeDirectory()
            )
        }
        let recoveryLocation = provenLocation(
            expectation: expectation,
            candidates: [source, stagedLocation]
        )
        return .trashStateIndeterminate(.init(
            source: source,
            expectation: expectation,
            reason: reason,
            recoveryLocation: recoveryLocation,
            reportedTrashURL: nil,
            stagingCleanupState: indeterminateCleanupState(
                staging: staging,
                recoveryLocation: recoveryLocation
            ),
            actualStagedExpectation: actualStagedExpectation
        ))
    }

    /// Keeps the staging directory, and reports it, while its slot may still hold the item or
    /// an unexpected entry; removes it once the slot is proven empty.
    static func indeterminateCleanupState(
        staging: Staging,
        recoveryLocation: WorkspaceFileSystemLocation?
    ) -> WorkspaceTrashStagingCleanupState {
        if recoveryLocation == staging.stagedLocation {
            return .removalIndeterminate(staging.stagedLocation)
        }
        return staging.removeDirectory()
    }

    static func noFollowExpectation(at url: URL) -> WorkspaceItemMutationExpectation? {
        guard url.isFileURL, !url.path(percentEncoded: false).utf8.contains(0) else { return nil }
        var status = stat()
        guard Darwin.lstat(url.path(percentEncoded: false), &status) == 0 else { return nil }
        return WorkspaceItemMutationExpectation(
            identity: .init(device: UInt64(UInt32(bitPattern: status.st_dev)), inode: UInt64(status.st_ino)),
            kind: WorkspaceFileSystemItemKind(mode: status.st_mode)
        )
    }

    static func unexpectedExpectation(
        at location: WorkspaceFileSystemLocation,
        expected: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemMutationExpectation? {
        guard let actual = try? WorkspaceNoFollowItemInspector.inspect(at: location),
              actual != expected
        else {
            return nil
        }
        return actual
    }

    static func parentExpectation(
        at location: WorkspaceFileSystemLocation
    ) -> WorkspaceItemMutationExpectation? {
        try? WorkspaceNoFollowItemInspector.inspectParent(of: location)
    }

    enum RetainedExpectationState: Equatable {
        case expected
        case missing
        case mismatch
    }
}

extension WorkspaceAnchoredItemTrasher {
    static func failure(for error: Error) -> WorkspaceItemMutationFailure {
        if let failure = error as? WorkspaceItemMutationFailure { return failure }
        guard let anchored = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch anchored {
        case .missing:
            .sourceMissing
        case .changedIdentity:
            .sourceChanged
        case .namespaceChanged, .symbolicLink, .notRegularFile, .unstable:
            .namespaceChanged
        case .durabilityFailed:
            .durabilityFailed
        case .cancelled:
            .cancelled
        case .unreadable, .changedContent, .cleanupFailed, .unsupportedVolume, .insufficientSpace,
             .readOnlyVolume, .writeNotPermitted:
            .unreadable
        }
    }
}
