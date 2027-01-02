import Foundation
import MarkdownCore
import WorkspaceKit

enum WorkspaceMutationRecoveryOperation: Equatable { case creation, relocation, textRecovery, trash }
enum WorkspaceMutationRecoverySecondaryAction: Equatable { case keepEditorCopy, showEditorCopy, stopTracking }

struct WorkspaceMutationReconciliationPrompt: Equatable {
    let recoveryID: UUID
    let operation: WorkspaceMutationRecoveryOperation
    let sourceURL: URL
    let secondaryAction: WorkspaceMutationRecoverySecondaryAction
}

enum WorkspaceCreationPublicationState: Equatable { case unknown, planned, prepared, committed }
enum WorkspaceMutationSessionCommitState: Equatable { case unknown, pending, committed }
typealias WorkspaceRelocationSessionCommitState = WorkspaceMutationSessionCommitState
typealias WorkspaceTrashSessionCommitState = WorkspaceMutationSessionCommitState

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
        id: UUID, source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        sourceParentBookmarkData: Data? = nil, sourceParentDisplayURL: URL? = nil,
        sourceLeafName: String? = nil, sourceParentAuthorityExpectation: WorkspaceItemMutationExpectation? = nil,
        sourceParentAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        expectedItemBookmarkData: Data? = nil, expectedItemDisplayURL: URL? = nil,
        expectedItemAuthorityLocation: WorkspaceFileSystemLocation? = nil,
        sessionCommitState: WorkspaceTrashSessionCommitState = .unknown,
        reason: WorkspaceItemMutationFailure, recoveryLocation: WorkspaceFileSystemLocation?,
        reportedTrashURL: URL?, reportedTrashBookmarkData: Data?,
        reportedTrashAuthorityLocation: WorkspaceFileSystemLocation?,
        cleanupState: WorkspaceTrashStagingCleanupState,
        actualStagedExpectation: WorkspaceItemMutationExpectation?,
        actualStagedEntryRecoveryLocation: WorkspaceFileSystemLocation?,
        records: [AppState.WorkspaceTrashSessionRecord], remainingSessionIDs: Set<ObjectIdentifier>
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
        if case let .removalIndeterminate(location) = cleanupState { return location }
        return nil
    }

    /// A persisted locator that failed restart validation must never fall back to its display
    /// URL. Recovery callers use this distinction to remain fail-closed instead of treating an
    /// unavailable bookmark as if no authority had ever been captured.
    var expectedItemAuthorityIsUnresolved: Bool {
        expectedItemBookmarkData != nil && expectedItemAuthorityLocation == nil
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
        case let .creation(creation): creation.id
        case let .relocation(relocation): relocation.id
        case let .trash(trash): trash.id
        case let .unavailable(unavailable): unavailable.record.id
        }
    }

    var operation: WorkspaceMutationRecoveryOperation {
        switch self {
        case .creation: .creation
        case .relocation: .relocation
        case .trash: .trash
        case let .unavailable(unavailable): unavailable.record.operation
        }
    }

    var sourceURL: URL {
        switch self {
        case let .creation(creation): creation.destination.fileURL
        case let .relocation(relocation): relocation.source.fileURL
        case let .trash(trash): trash.source.fileURL
        case let .unavailable(unavailable): unavailable.record.sourceURL
        }
    }

    var remainingSessionIDs: Set<ObjectIdentifier> {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(relocation): relocation.remainingSessionIDs
        case let .trash(trash): trash.remainingSessionIDs
        }
    }

    var remainingSessions: [DocumentSession] {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(relocation):
            relocation.records.compactMap {
                relocation.remainingSessionIDs.contains(ObjectIdentifier($0.session)) ? $0.session : nil
            }
        case let .trash(trash):
            trash.records.compactMap {
                trash.remainingSessionIDs.contains(ObjectIdentifier($0.session)) ? $0.session : nil
            }
        }
    }

    var retainedCandidateLocations: [WorkspaceFileSystemLocation] {
        switch self {
        case let .creation(creation):
            [creation.destination] + [
                creation.destinationParentAuthorityLocation, creation.recoveryState.location,
                creation.publicationSource, creation.createdItemAuthorityLocation,
            ].compactMap(\.self)
        case let .relocation(relocation):
            [relocation.source, relocation.destination] + [
                relocation.sourceParentAuthorityLocation, relocation.destinationParentAuthorityLocation,
                relocation.relocatedItemAuthorityLocation,
            ].compactMap(\.self)
        case let .trash(trash):
            [trash.source] + [
                trash.sourceParentAuthorityLocation, trash.expectedItemAuthorityLocation,
                trash.recoveryLocation, trash.reportedTrashAuthorityLocation,
                trash.stagingCleanupLocation, trash.actualStagedEntryRecoveryLocation,
            ].compactMap(\.self)
        case .unavailable: []
        }
    }
}

enum WorkspaceReconciliationResult {
    case creation
    case relocation([AppState.WorkspaceSessionRelocationRecord])
    case trashFinished([AppState.WorkspaceTrashSessionRecord])
    case trashRestored([AppState.WorkspaceTrashSessionRecord])
}

@MainActor
extension AppState {
    struct ResolvedRelocationAuthorities {
        var context: WorkspaceRelocationRecoveryContext
        var sourceParentResolvedFromBookmark = false
        var destinationParentResolvedFromBookmark = false
    }

    enum RelocationAuthoritySlot: Equatable { case source, destination, relocatedItem }

    struct RelocationEntryAuthority {
        let slot: RelocationAuthoritySlot
        let location: WorkspaceFileSystemLocation?
        let parentExpectation: WorkspaceItemMutationExpectation
        let resolvedFromBookmark: Bool
    }

    struct RelocationTargetEntry {
        let location: WorkspaceFileSystemLocation
        let parentExpectation: WorkspaceItemMutationExpectation
        let leafName: String
    }
}

enum WorkspaceMutationError: LocalizedError {
    case invalidName, workspaceRootIsImmutable, operationAlreadyInProgress, imageInsertionInProgress
    case unavailableWorkspaceDirectory
    case itemAlreadyExists(URL), folderNotWritable(URL), volumeCannotAddItems(URL), nameNotChecked(URL)
    case itemOutsideWorkspace(URL)
    case staleWorkspaceSnapshot(URL), unprovenSessionAuthority(URL)
    case indeterminateSession(URL), unsavedChanges(URL), sessionDestinationConflict(URL)
    case trashStagingCleanupRequired(URL), unexpectedDestination(URL)
    case operationFailed(WorkspaceItemMutationFailure, URL)
    case indeterminateOperation(URL, WorkspaceItemMutationFailure)

    var errorDescription: String? {
        switch self {
        case .invalidName: "The item name must be one filename without path traversal."
        case .workspaceRootIsImmutable: "The workspace root cannot be renamed, moved, or trashed from the sidebar."
        case let .itemAlreadyExists(url): "\(url.lastPathComponent) already exists in this folder. Choose another name."
        case let .folderNotWritable(url):
            "Cannot create an item in \(url.lastPathComponent). Check permissions on this folder and the workspace "
                + "root, and make sure the disk is writable."
        case let .nameNotChecked(url):
            "Could not check whether \(url.lastPathComponent) already exists. Try a shorter name."
        case let .volumeCannotAddItems(url):
            "Items cannot be added to \(url.lastPathComponent). Its disk, such as one formatted as exFAT or "
                + "FAT32, cannot create them safely."
        case let .itemOutsideWorkspace(url): "\(url.lastPathComponent) is outside the active workspace."
        case let .staleWorkspaceSnapshot(url):
            "\(url.lastPathComponent) changed after the workspace snapshot. Refresh and try again."
        case let .unprovenSessionAuthority(url): "The editor can no longer prove ownership of \(url.lastPathComponent)."
        case let .indeterminateSession(url): "\(url.lastPathComponent) already requires filesystem reconciliation."
        case let .unsavedChanges(url): "Save or discard changes in \(url.lastPathComponent) before moving it to Trash."
        case let .sessionDestinationConflict(url):
            "An editor session or pending editor state already owns \(url.lastPathComponent)."
        case .operationAlreadyInProgress: "Another workspace filesystem operation is still in progress."
        case .imageInsertionInProgress:
            "Wait for the current image insertion to finish before moving workspace items."
        case .unavailableWorkspaceDirectory:
            "The selected workspace folder is no longer available. Refresh and try again."
        case let .trashStagingCleanupRequired(url):
            "Plainsong could not remove its hidden staging folder \(url.lastPathComponent) from the workspace."
        case let .unexpectedDestination(url): "The file operation completed at an unexpected location: \(url.path)."
        case let .operationFailed(failure, url): "Could not move \(url.lastPathComponent): \(failure)."
        case let .indeterminateOperation(url, failure):
            "The final location of \(url.lastPathComponent) could not be proven (\(failure))."
        }
    }
}
