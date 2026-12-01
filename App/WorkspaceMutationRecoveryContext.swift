import Foundation
import MarkdownCore
import WorkspaceKit

enum WorkspaceMutationRecoveryOperation: Equatable {
    case creation
    case relocation
    case textRecovery
    case trash
}

enum WorkspaceMutationRecoverySecondaryAction: Equatable {
    case keepEditorCopy
    case showEditorCopy
    case stopTracking
}

struct WorkspaceMutationReconciliationPrompt: Equatable {
    let recoveryID: UUID
    let operation: WorkspaceMutationRecoveryOperation
    let sourceURL: URL
    let secondaryAction: WorkspaceMutationRecoverySecondaryAction
}

struct WorkspaceCreationRecoveryContext {
    let id: UUID
    let destination: WorkspaceFileSystemLocation
    let kind: AppState.WorkspaceCreationKind
    let parentExpectation: WorkspaceItemMutationExpectation?
    var destinationParentBookmarkData: Data?
    var destinationParentDisplayURL: URL?
    var destinationLeafName: String?
    var destinationParentAuthorityExpectation: WorkspaceItemMutationExpectation?
    var destinationParentAuthorityLocation: WorkspaceFileSystemLocation?
    var publicationState: WorkspaceCreationPublicationState = .unknown
    var isPlanned: Bool
    var expectedCreatedItem: WorkspaceItemMutationExpectation?
    var reason: WorkspaceItemMutationFailure
    var recoveryState: WorkspaceItemCreationRecoveryState
    var recoveryExpectation: WorkspaceItemMutationExpectation?
    var publicationSource: WorkspaceFileSystemLocation?
    var createdItemBookmarkData: Data?
    var createdItemDisplayURL: URL?
    var createdItemAuthorityLocation: WorkspaceFileSystemLocation?
    var actualPublishedExpectation: WorkspaceItemMutationExpectation?

    var destinationParentAuthorityIsUnresolved: Bool {
        destinationParentBookmarkData != nil &&
            destinationParentAuthorityLocation == nil
    }

    var createdItemAuthorityIsUnresolved: Bool {
        createdItemBookmarkData != nil && createdItemAuthorityLocation == nil
    }
}

enum WorkspaceCreationPublicationState: Equatable {
    case unknown
    case planned
    case prepared
    case committed
}

struct WorkspaceRelocationRecoveryContext {
    let id: UUID
    let source: WorkspaceFileSystemLocation
    let destination: WorkspaceFileSystemLocation
    let expectation: WorkspaceItemMutationExpectation
    let sourceParentExpectation: WorkspaceItemMutationExpectation
    let destinationParentExpectation: WorkspaceItemMutationExpectation
    var sourceParentBookmarkData: Data?
    var sourceParentDisplayURL: URL?
    var sourceLeafName: String?
    var sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation
    var sourceParentAuthorityLocation: WorkspaceFileSystemLocation?
    var destinationParentBookmarkData: Data?
    var destinationParentDisplayURL: URL?
    var destinationLeafName: String?
    var destinationParentAuthorityExpectation: WorkspaceItemMutationExpectation
    var destinationParentAuthorityLocation: WorkspaceFileSystemLocation?
    var relocatedItemBookmarkData: Data?
    var relocatedItemDisplayURL: URL?
    var relocatedItemAuthorityLocation: WorkspaceFileSystemLocation?
    var sessionCommitState: WorkspaceRelocationSessionCommitState
    var reason: WorkspaceItemMutationFailure
    var actualMovedExpectation: WorkspaceItemMutationExpectation?
    let records: [AppState.WorkspaceSessionRelocationRecord]
    var remainingSessionIDs: Set<ObjectIdentifier>
}

enum WorkspaceRelocationSessionCommitState: Equatable {
    case unknown
    case pending
    case committed
}

struct WorkspaceTrashRecoveryContext {
    let id: UUID
    let source: WorkspaceFileSystemLocation
    let expectation: WorkspaceItemMutationExpectation
    let sourceParentExpectation: WorkspaceItemMutationExpectation
    var sourceParentBookmarkData: Data?
    var sourceParentDisplayURL: URL?
    var sourceLeafName: String?
    var sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation
    var sourceParentAuthorityLocation: WorkspaceFileSystemLocation?
    var expectedItemBookmarkData: Data?
    var expectedItemDisplayURL: URL?
    var expectedItemAuthorityLocation: WorkspaceFileSystemLocation?
    var sessionCommitState: WorkspaceTrashSessionCommitState
    var reason: WorkspaceItemMutationFailure
    var recoveryLocation: WorkspaceFileSystemLocation?
    var reportedTrashURL: URL?
    var reportedTrashBookmarkData: Data?
    var reportedTrashAuthorityLocation: WorkspaceFileSystemLocation?
    var cleanupState: WorkspaceTrashStagingCleanupState
    var actualStagedExpectation: WorkspaceItemMutationExpectation?
    var actualStagedEntryRecoveryLocation: WorkspaceFileSystemLocation?
    let records: [AppState.WorkspaceTrashSessionRecord]
    var remainingSessionIDs: Set<ObjectIdentifier>

    init(
        id: UUID,
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        sourceParentBookmarkData: Data? = nil,
        sourceParentDisplayURL: URL? = nil,
        sourceLeafName: String? = nil,
        sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation? = nil,
        sourceParentAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        expectedItemBookmarkData: Data? = nil,
        expectedItemDisplayURL: URL? = nil,
        expectedItemAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        sessionCommitState: WorkspaceTrashSessionCommitState = .unknown,
        reason: WorkspaceItemMutationFailure,
        recoveryLocation: WorkspaceFileSystemLocation?,
        reportedTrashURL: URL?,
        reportedTrashBookmarkData: Data?,
        reportedTrashAuthorityLocation: WorkspaceFileSystemLocation?,
        cleanupState: WorkspaceTrashStagingCleanupState,
        actualStagedExpectation: WorkspaceItemMutationExpectation?,
        actualStagedEntryRecoveryLocation: WorkspaceFileSystemLocation?,
        records: [AppState.WorkspaceTrashSessionRecord],
        remainingSessionIDs: Set<ObjectIdentifier>
    ) {
        self.id = id
        self.source = source
        self.expectation = expectation
        self.sourceParentExpectation = sourceParentExpectation
        self.sourceParentBookmarkData = sourceParentBookmarkData
        self.sourceParentDisplayURL = sourceParentDisplayURL
        self.sourceLeafName = sourceLeafName
        self.sourceParentAuthorityExpectation =
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        self.sourceParentAuthorityLocation = sourceParentAuthorityLocation
        self.expectedItemBookmarkData = expectedItemBookmarkData
        self.expectedItemDisplayURL = expectedItemDisplayURL
        self.expectedItemAuthorityLocation = expectedItemAuthorityLocation
        self.sessionCommitState = sessionCommitState
        self.reason = reason
        self.recoveryLocation = recoveryLocation
        self.reportedTrashURL = reportedTrashURL
        self.reportedTrashBookmarkData = reportedTrashBookmarkData
        self.reportedTrashAuthorityLocation = reportedTrashAuthorityLocation
        self.cleanupState = cleanupState
        self.actualStagedExpectation = actualStagedExpectation
        self.actualStagedEntryRecoveryLocation = actualStagedEntryRecoveryLocation
        self.records = records
        self.remainingSessionIDs = remainingSessionIDs
    }

    var stagingCleanupLocation: WorkspaceFileSystemLocation? {
        guard case let .removalIndeterminate(location) = cleanupState else { return nil }
        return location
    }

    /// A persisted locator that failed restart validation must never fall back to its display
    /// URL. Recovery callers use this distinction to remain fail-closed instead of treating an
    /// unavailable bookmark as if no authority had ever been captured.
    var expectedItemAuthorityIsUnresolved: Bool {
        expectedItemBookmarkData != nil && expectedItemAuthorityLocation == nil
    }

    var sourceParentAuthorityIsUnresolved: Bool {
        sourceParentBookmarkData != nil && sourceParentAuthorityLocation == nil
    }

    var reportedTrashAuthorityIsUnresolved: Bool {
        reportedTrashBookmarkData != nil && reportedTrashAuthorityLocation == nil
    }
}

enum WorkspaceTrashSessionCommitState: Equatable {
    case unknown
    case pending
    case committed
}

struct UnavailableMutationRecovery {
    let record: WorkspaceMutationOperationRecoveryRecord
    let failure: WorkspaceMutationOperationRecoveryError
}

enum WorkspaceMutationRecoveryContext {
    case creation(WorkspaceCreationRecoveryContext)
    case relocation(WorkspaceRelocationRecoveryContext)
    case trash(WorkspaceTrashRecoveryContext)
    case unavailable(UnavailableMutationRecovery)

    var id: UUID {
        switch self {
        case let .creation(context):
            context.id
        case let .relocation(context):
            context.id
        case let .trash(context):
            context.id
        case let .unavailable(context):
            context.record.id
        }
    }

    var operation: WorkspaceMutationRecoveryOperation {
        switch self {
        case .creation:
            .creation
        case .relocation:
            .relocation
        case .trash:
            .trash
        case let .unavailable(context):
            context.record.operation
        }
    }

    var sourceURL: URL {
        switch self {
        case let .creation(context):
            context.destination.fileURL
        case let .relocation(context):
            context.source.fileURL
        case let .trash(context):
            context.source.fileURL
        case let .unavailable(context):
            context.record.sourceURL
        }
    }

    var remainingSessionIDs: Set<ObjectIdentifier> {
        switch self {
        case .creation:
            []
        case let .relocation(context):
            context.remainingSessionIDs
        case let .trash(context):
            context.remainingSessionIDs
        case .unavailable:
            []
        }
    }

    var remainingSessions: [DocumentSession] {
        switch self {
        case .creation:
            []
        case let .relocation(context):
            context.records.compactMap { record in
                context.remainingSessionIDs.contains(ObjectIdentifier(record.session))
                    ? record.session
                    : nil
            }
        case let .trash(context):
            context.records.compactMap { record in
                context.remainingSessionIDs.contains(ObjectIdentifier(record.session))
                    ? record.session
                    : nil
            }
        case .unavailable:
            []
        }
    }

    var retainedCandidateLocations: [WorkspaceFileSystemLocation] {
        switch self {
        case let .creation(context):
            [context.destination] +
                [
                    context.destinationParentAuthorityLocation,
                    context.recoveryState.location,
                    context.publicationSource,
                    context.createdItemAuthorityLocation,
                ].compactMap { $0 }
        case let .relocation(context):
            [context.source, context.destination] +
                [
                    context.sourceParentAuthorityLocation,
                    context.destinationParentAuthorityLocation,
                    context.relocatedItemAuthorityLocation,
                ].compactMap { $0 }
        case let .trash(context):
            [context.source] + [
                context.sourceParentAuthorityLocation,
                context.expectedItemAuthorityLocation,
                context.recoveryLocation,
                context.reportedTrashAuthorityLocation,
                context.stagingCleanupLocation,
                context.actualStagedEntryRecoveryLocation,
            ].compactMap { $0 }
        case .unavailable:
            []
        }
    }
}

enum WorkspaceReconciliationResult {
    case creation
    case relocation([AppState.WorkspaceSessionRelocationRecord])
    case trashFinished([AppState.WorkspaceTrashSessionRecord])
    case trashRestored([AppState.WorkspaceTrashSessionRecord])
}
