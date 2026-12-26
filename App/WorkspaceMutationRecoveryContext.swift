import Foundation
import MarkdownCore
import WorkspaceKit

enum WorkspaceMutationRecoveryOperation: Equatable {
    case creation, relocation, textRecovery, trash
}

enum WorkspaceMutationRecoverySecondaryAction: Equatable {
    case keepEditorCopy, showEditorCopy, stopTracking
}

struct WorkspaceMutationReconciliationPrompt: Equatable {
    let recoveryID: UUID
    let operation: WorkspaceMutationRecoveryOperation
    let sourceURL: URL
    let secondaryAction: WorkspaceMutationRecoverySecondaryAction
}

enum WorkspaceCreationPublicationState: Equatable { case unknown, planned, prepared, committed }
enum WorkspaceRelocationSessionCommitState: Equatable { case unknown, pending, committed }
enum WorkspaceTrashSessionCommitState: Equatable { case unknown, pending, committed }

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
        destinationParentBookmarkData != nil && destinationParentAuthorityLocation == nil
    }

    var createdItemAuthorityIsUnresolved: Bool {
        createdItemBookmarkData != nil && createdItemAuthorityLocation == nil
    }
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
    var records: [AppState.WorkspaceTrashSessionRecord]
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
        self.sourceParentAuthorityExpectation = sourceParentAuthorityExpectation ?? sourceParentExpectation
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
        case let .creation(c): c.id
        case let .relocation(r): r.id
        case let .trash(t): t.id
        case let .unavailable(u): u.record.id
        }
    }

    var operation: WorkspaceMutationRecoveryOperation {
        switch self {
        case .creation: .creation
        case .relocation: .relocation
        case .trash: .trash
        case let .unavailable(u): u.record.operation
        }
    }

    var sourceURL: URL {
        switch self {
        case let .creation(c): c.destination.fileURL
        case let .relocation(r): r.source.fileURL
        case let .trash(t): t.source.fileURL
        case let .unavailable(u): u.record.sourceURL
        }
    }

    var remainingSessionIDs: Set<ObjectIdentifier> {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(r): r.remainingSessionIDs
        case let .trash(t): t.remainingSessionIDs
        }
    }

    var remainingSessions: [DocumentSession] {
        switch self {
        case .creation, .unavailable:
            []
        case let .relocation(r):
            r.records.compactMap { r.remainingSessionIDs.contains(ObjectIdentifier($0.session)) ? $0.session : nil }
        case let .trash(t):
            t.records.compactMap { t.remainingSessionIDs.contains(ObjectIdentifier($0.session)) ? $0.session : nil }
        }
    }

    var retainedCandidateLocations: [WorkspaceFileSystemLocation] {
        switch self {
        case let .creation(c):
            [c.destination] + [
                c.destinationParentAuthorityLocation, c.recoveryState.location,
                c.publicationSource, c.createdItemAuthorityLocation,
            ].compactMap { $0 }
        case let .relocation(r):
            [r.source, r.destination] + [
                r.sourceParentAuthorityLocation, r.destinationParentAuthorityLocation,
                r.relocatedItemAuthorityLocation,
            ].compactMap { $0 }
        case let .trash(t):
            [t.source] + [
                t.sourceParentAuthorityLocation, t.expectedItemAuthorityLocation,
                t.recoveryLocation, t.reportedTrashAuthorityLocation,
                t.stagingCleanupLocation, t.actualStagedEntryRecoveryLocation,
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
