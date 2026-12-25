import Darwin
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
        self.destination = destination; self.reason = reason; self.recoveryState = recoveryState
        self.createdExpectation = createdExpectation; self.recoveryExpectation = recoveryExpectation
        self.publicationSource = publicationSource; self.actualPublishedExpectation = actualPublishedExpectation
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
            do { _ = try WorkspaceNoFollowItemInspector.inspectExact(at: loc) } catch WorkspaceAnchoredFileSystemError
                .missing
            {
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
            return publish(
                prepared, using: plan, recordingCreatedArtifact: recordingCreatedArtifact,
                mutationHooks: filePublicationHooks(hooks), preparingCommit: { _ in () },
                terminalValidation: { hooks.emit(.postflight); try validatePublishedFile(prepared.artifact, plan: plan)
                }
            )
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
            return publish(
                prepared, using: plan, recordingCreatedArtifact: recordingCreatedArtifact,
                mutationHooks: directoryPublicationHooks(hooks), preparingCommit: { _ in hooks.emit(.didCreate) },
                terminalValidation: { hooks.emit(.postflight); try validatePublishedDirectory(prepared, plan: plan) }
            )
        }
    }
}

private extension WorkspaceAnchoredItemCreator {
    struct PreparedArtifact {
        let artifact: WorkspacePreparedItemCreationArtifact
        let directoryPolicy: WorkspaceDirectoryClonePolicy?
    }

    enum StagingPreparation { case prepared(PreparedArtifact), failed(WorkspaceItemCreationOutcome) }

    static func validStagingLocation(for plan: WorkspaceItemCreationPlan,
                                     kind: WorkspaceItemCreationPlanKind) -> WorkspaceFileSystemLocation?
    {
        guard plan.kind == kind, let staging = plan.stagingLocation,
              staging.rootAuthority == plan.destination.rootAuthority, staging != plan.destination,
              !staging.relativePath.isEmpty, !staging.relativePath.containsPathSeparator,
              staging.relativePath.hasPrefix(".plainsong-create-")
        else { return nil }
        return staging
    }

    static func prepareFileArtifact(
        at staging: WorkspaceFileSystemLocation,
        destination: WorkspaceFileSystemLocation,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> StagingPreparation {
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: staging) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(at: staging, hooks: hooks) { chain, parent, leaf in
                    let rootExp = staging.rootAuthority.directoryMutationExpectation
                    try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                        parentDescriptor: parent,
                        expectation: rootExp
                    )
                    do { try WorkspaceAnchoredFileSystem.validateMissingName(parentDescriptor: parent, leaf: leaf)
                    } catch WorkspaceAnchoredFileSystemError.changedIdentity {
                        return .failed(.notCreated(.destinationExists))
                    }
                    try chain.validateNamespace()
                    try WorkspaceAnchoredFileSystem.checkCancellation()

                    let raw = leaf.withCStringPreservingErrno {
                        Darwin.openat(parent, $0, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, mode_t(0o666))
                    }
                    guard let fd = OwnedFD(taking: raw) else { return .failed(.notCreated(containedFailure(errno))) }

                    let metadata: WorkspaceCoherentFileMetadata
                    do { metadata = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: fd.rawValue)
                    } catch {
                        return .failed(indeterminateStaging(
                            destination: destination,
                            staging: staging,
                            reason: creationFailure(for: error),
                            artifact: nil
                        ))
                    }
                    let artifact = WorkspacePreparedItemCreationArtifact(
                        location: staging, expectation: .init(identity: metadata.identity, kind: .regularFile)
                    )
                    do {
                        try chain.validateNamespace()
                        try WorkspaceAnchoredFileSystem.validateNameStillReferencesDescriptor(
                            parentDescriptor: parent,
                            leaf: leaf,
                            metadata: metadata
                        )
                        guard DarwinFS.syncDescriptor(fd.rawValue) == 0
                        else { throw WorkspaceAnchoredFileSystemError.durabilityFailed }
                        try hooks.check(.syncCommittedDirectory)
                        try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                            parentDescriptor: parent,
                            expectation: rootExp
                        )
                        try WorkspaceAnchoredFileSystem.validateNameStillReferencesDescriptor(
                            parentDescriptor: parent,
                            leaf: leaf,
                            metadata: metadata
                        )
                        try chain.validateNamespace()
                        guard try WorkspaceNoFollowItemInspector.inspectExact(at: staging) == artifact.expectation
                        else {
                            throw WorkspaceAnchoredFileSystemError.namespaceChanged
                        }
                    } catch {
                        return .failed(indeterminateStaging(
                            destination: destination,
                            staging: staging,
                            reason: creationFailure(for: error),
                            artifact: artifact
                        ))
                    }
                    return .prepared(.init(artifact: artifact, directoryPolicy: nil))
                }
            }
        } catch {
            return .failed(.notCreated(creationFailure(for: error)))
        }
    }

    static func prepareDirectoryArtifact(
        at staging: WorkspaceFileSystemLocation,
        destination: WorkspaceFileSystemLocation,
        hooks: WorkspaceItemCreationHooks
    ) -> StagingPreparation {
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: staging) {
                try WorkspaceAnchoredFileSystem
                    .withAnchoredParent(at: staging, hooks: .production) { chain, parent, leaf in
                        let rootExp = staging.rootAuthority.directoryMutationExpectation
                        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                            parentDescriptor: parent,
                            expectation: rootExp
                        )
                        do { try WorkspaceAnchoredFileSystem.validateMissingName(parentDescriptor: parent, leaf: leaf)
                        } catch WorkspaceAnchoredFileSystemError.changedIdentity {
                            return .failed(.notCreated(.destinationExists))
                        }
                        try hooks.check(.createDirectory)
                        try chain.validateNamespace()
                        try WorkspaceAnchoredFileSystem.checkCancellation()

                        let cloneResult: WorkspaceDirectoryCloneResult
                        do { cloneResult = try cloneEmptyDirectory(to: staging, hooks: hooks) } catch {
                            return .failed(.notCreated(creationFailure(for: error)))
                        }
                        let fd: OwnedFD
                        do { fd = try openContainedDirectory(at: staging) } catch {
                            return .failed(indeterminateStaging(
                                destination: destination,
                                staging: staging,
                                reason: creationFailure(for: error),
                                artifact: nil
                            ))
                        }
                        let artifact: WorkspacePreparedItemCreationArtifact
                        let policy: WorkspaceDirectoryClonePolicy
                        do {
                            let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue)
                            artifact = WorkspacePreparedItemCreationArtifact(
                                location: staging,
                                expectation: .init(identity: identity, kind: .directory)
                            )
                            policy = try WorkspaceDirectoryCloneSourceSupport
                                .captureCreatedDirectoryPolicy(descriptor: fd.rawValue)
                        } catch {
                            return .failed(indeterminateStaging(
                                destination: destination,
                                staging: staging,
                                reason: creationFailure(for: error),
                                artifact: nil
                            ))
                        }
                        guard cloneResult.sourceRemainedExact else {
                            return .failed(indeterminateStaging(
                                destination: destination,
                                staging: staging,
                                reason: .namespaceChanged,
                                artifact: artifact
                            ))
                        }
                        do {
                            try validateStagedDir(
                                fd.rawValue,
                                artifact: artifact,
                                policy: policy,
                                chain: chain,
                                parent: parent,
                                leaf: leaf,
                                rootExp: rootExp
                            )
                            try hooks.check(.syncCreatedDirectory)
                            guard DarwinFS.syncDescriptor(fd.rawValue) == 0
                            else { throw WorkspaceItemMutationFailure.durabilityFailed }
                            hooks.emit(.willSyncParent)
                            try hooks.check(.syncParent)
                            try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                            try validateStagedDir(
                                fd.rawValue,
                                artifact: artifact,
                                policy: policy,
                                chain: chain,
                                parent: parent,
                                leaf: leaf,
                                rootExp: rootExp
                            )
                        } catch {
                            return .failed(indeterminateStaging(
                                destination: destination,
                                staging: staging,
                                reason: creationFailure(for: error),
                                artifact: artifact
                            ))
                        }
                        return .prepared(.init(artifact: artifact, directoryPolicy: policy))
                    }
            }
        } catch {
            return .failed(.notCreated(creationFailure(for: error)))
        }
    }

    static func publish(
        _ prepared: PreparedArtifact,
        using plan: WorkspaceItemCreationPlan,
        recordingCreatedArtifact: (WorkspacePreparedItemCreationArtifact) throws -> Void,
        mutationHooks: WorkspaceItemMutationHooks,
        preparingCommit: (WorkspaceItemRelocation) throws -> some Any,
        terminalValidation: () throws -> Void
    ) -> WorkspaceItemCreationOutcome {
        do { try recordingCreatedArtifact(prepared.artifact) } catch {
            return indeterminatePrepared(prepared.artifact, plan: plan, reason: .commitPreparationFailed, actual: nil)
        }
        let outcome = WorkspaceAnchoredItemMutator.relocate(
            prepared.artifact.location, to: plan.destination, expecting: prepared.artifact.expectation,
            sourceParentExpectation: prepared.artifact.location.rootAuthority.directoryMutationExpectation,
            destinationParentExpectation: plan.parentExpectation, preparingCommit: preparingCommit, hooks: mutationHooks
        )
        switch outcome {
        case let .notMoved(reason):
            return indeterminatePrepared(prepared.artifact, plan: plan, reason: reason, actual: nil)
        case let .movedButIndeterminate(indet):
            let proven = indet
                .actualMovedExpectation ??
                ((try? WorkspaceNoFollowItemInspector.inspectExact(at: plan.destination)) == prepared.artifact
                    .expectation ? prepared.artifact.expectation : nil)
            return indeterminatePrepared(prepared.artifact, plan: plan, reason: indet.reason, actual: proven)
        case .movedAndDurable:
            do {
                try terminalValidation()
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

    static func validateStagedDir(
        _ fd: Int32, artifact: WorkspacePreparedItemCreationArtifact, policy: WorkspaceDirectoryClonePolicy,
        chain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain, parent: Int32, leaf: String,
        rootExp: WorkspaceItemMutationExpectation
    ) throws {
        try chain.validateNamespace()
        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
            parentDescriptor: parent,
            expectation: rootExp
        )
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd) == artifact.expectation.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try WorkspaceDirectoryCloneSourceSupport.validateCreatedDirectory(descriptor: fd, expecting: policy)
        guard let entry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(parentDescriptor: parent, leaf: leaf),
              entry.mutationExpectation == artifact.expectation
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    static func validatePublishedFile(
        _ artifact: WorkspacePreparedItemCreationArtifact,
        plan: WorkspaceItemCreationPlan
    ) throws {
        guard try WorkspaceNoFollowItemInspector.inspectParent(of: plan.destination) == plan.parentExpectation,
              try WorkspaceNoFollowItemInspector.inspectExact(at: plan.destination) == artifact.expectation,
              try WorkspaceNoFollowItemInspector.inspectParent(of: plan.destination) == plan.parentExpectation
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    static func validatePublishedDirectory(_ prepared: PreparedArtifact, plan: WorkspaceItemCreationPlan) throws {
        guard let policy = prepared.directoryPolicy else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        try validatePublishedFile(prepared.artifact, plan: plan)
        let fd = try openContainedDirectory(at: plan.destination)
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue) == prepared.artifact.expectation
            .identity
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        let published = try WorkspaceDirectoryCloneSourceSupport.captureCreatedDirectoryPolicy(descriptor: fd.rawValue)
        guard published.extendedAttributes == policy.extendedAttributes
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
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

    static func indeterminatePrepared(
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

    static func stagingState(
        at loc: WorkspaceFileSystemLocation, expecting exp: WorkspaceItemMutationExpectation?
    ) -> (WorkspaceItemCreationRecoveryState, WorkspaceItemMutationExpectation?) {
        do {
            let actual = try WorkspaceNoFollowItemInspector.inspectExact(at: loc)
            return actual == exp ? (.retained(loc), exp) : (.unknown, nil)
        } catch WorkspaceAnchoredFileSystemError.missing { return (.none, nil) } catch { return (.unknown, nil) }
    }

    static func cloneEmptyDirectory(to destination: WorkspaceFileSystemLocation,
                                    hooks: WorkspaceItemCreationHooks) throws -> WorkspaceDirectoryCloneResult
    {
        let device = destination.rootAuthority.physicalIdentity.device
        return try WorkspaceDirectoryCloneSourceRegistry.shared.withSource(
            for: device,
            create: { try WorkspaceDirectoryCloneSourceSupport.makeUnlinkedSource(
                appropriateFor: destination,
                hooks: hooks
            ) },
            validate: { try WorkspaceDirectoryCloneSourceSupport.validateUnlinkedSource($0, expectedDevice: device) }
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
                source,
                expectedDevice: device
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

    static func filePublicationHooks(_ hooks: WorkspaceAnchoredFileSystem.Hooks) -> WorkspaceItemMutationHooks {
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

    static func directoryPublicationHooks(_ hooks: WorkspaceItemCreationHooks) -> WorkspaceItemMutationHooks {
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
        if let f = error as? WorkspaceItemMutationFailure { return f }
        guard let a = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch a {
        case .missing, .symbolicLink, .notRegularFile, .namespaceChanged, .unstable: .destinationChanged
        case .changedIdentity: .destinationExists
        case .durabilityFailed: .durabilityFailed
        case .cleanupFailed: .rollbackFailed
        case .cancelled: .cancelled
        default: .unreadable
        }
    }
}
