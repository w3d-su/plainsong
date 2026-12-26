import Foundation

public enum WorkspaceItemCreationRecoveryState: Sendable, Equatable {
    case none, unknown
    case retained(WorkspaceFileSystemLocation)
    case removalIndeterminate(WorkspaceFileSystemLocation)

    public var location: WorkspaceFileSystemLocation? {
        switch self {
        case .none, .unknown: nil
        case let .retained(loc), let .removalIndeterminate(loc): loc
        }
    }
}

public struct WorkspaceCreatedItem: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation

    public init(location: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation) {
        self.location = location
        self.expectation = expectation
    }
}

public struct WorkspaceIndeterminateItemCreation: Sendable, Equatable {
    public let destination: WorkspaceFileSystemLocation
    public let reason: WorkspaceItemMutationFailure
    public let recoveryState: WorkspaceItemCreationRecoveryState
    public let createdExpectation: WorkspaceItemMutationExpectation?
    public let recoveryExpectation: WorkspaceItemMutationExpectation?
    public let publicationSource: WorkspaceFileSystemLocation?
    public let actualPublishedExpectation: WorkspaceItemMutationExpectation?

    public init(
        destination: WorkspaceFileSystemLocation,
        reason: WorkspaceItemMutationFailure,
        recoveryState: WorkspaceItemCreationRecoveryState,
        createdExpectation: WorkspaceItemMutationExpectation? = nil,
        recoveryExpectation: WorkspaceItemMutationExpectation? = nil,
        publicationSource: WorkspaceFileSystemLocation? = nil,
        actualPublishedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        self.destination = destination
        self.reason = reason
        self.recoveryState = recoveryState
        self.createdExpectation = createdExpectation
        self.recoveryExpectation = recoveryExpectation
        self.publicationSource = publicationSource
        self.actualPublishedExpectation = actualPublishedExpectation
    }
}

public enum WorkspaceItemCreationOutcome: Sendable, Equatable {
    case notCreated(WorkspaceItemMutationFailure)
    case createdAndDurable(WorkspaceCreatedItem)
    case creationStateIndeterminate(WorkspaceIndeterminateItemCreation)
}

public enum WorkspaceItemCreationPlanKind: Sendable, Equatable { case file, folder }

public struct WorkspaceItemCreationPlan: Sendable, Equatable {
    public let kind: WorkspaceItemCreationPlanKind
    public let destination: WorkspaceFileSystemLocation
    public let parentExpectation: WorkspaceItemMutationExpectation
    public let stagingLocation: WorkspaceFileSystemLocation?
}

public struct WorkspacePreparedItemCreationArtifact: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation

    public init(location: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation) {
        self.location = location
        self.expectation = expectation
    }
}

enum WorkspaceItemCreationEvent: Equatable {
    case willCreate, didCreateName, didCreate, willSyncParent, postflight
    case willUnlinkDirectorySource(Int32, URL)
    case willRemoveVerifiedDirectorySource(Int32, URL)
    case willCloneDirectorySource(Int32)
}

enum WorkspaceItemCreationInjectedCall: Hashable { case createDirectory, syncCreatedDirectory, syncParent }

struct WorkspaceItemCreationHooks {
    static let production = WorkspaceItemCreationHooks()
    let eventHandler: (@Sendable (WorkspaceItemCreationEvent) -> Void)?
    let injectedFailure: (@Sendable (WorkspaceItemCreationInjectedCall) -> WorkspaceItemMutationFailure?)?

    init(
        eventHandler: (@Sendable (WorkspaceItemCreationEvent) -> Void)? = nil,
        injectedFailure: (@Sendable (WorkspaceItemCreationInjectedCall) -> WorkspaceItemMutationFailure?)? = nil
    ) {
        self.eventHandler = eventHandler
        self.injectedFailure = injectedFailure
    }

    func emit(_ event: WorkspaceItemCreationEvent) {
        eventHandler?(event)
    }

    func check(_ call: WorkspaceItemCreationInjectedCall) throws {
        if let failure = injectedFailure?(call) { throw failure }
    }
}
