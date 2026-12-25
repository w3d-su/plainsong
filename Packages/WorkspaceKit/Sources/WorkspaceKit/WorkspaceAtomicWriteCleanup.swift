import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    struct ArtifactRemovalContext {
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let hooks: Hooks
    }

    struct ArtifactRemovalTarget {
        let name: String
        let location: WorkspaceFileSystemLocation
        let expectedIdentity: WorkspaceFileSystemIdentity?
        let borrowedDescriptor: Int32?
    }

    struct ArtifactRemovalResult {
        let state: WorkspaceFileWriteArtifactState
        let failureReason: WorkspaceAnchoredFileSystemError?
    }

    private struct QuarantinedArtifact {
        let name: String
        let location: WorkspaceFileSystemLocation
    }

    private enum QuarantineAttempt {
        case quarantined(QuarantinedArtifact)
        case failed(ArtifactRemovalResult)
    }

    private enum ArtifactIdentityObservation {
        case matchesExpected, missingOrDifferent
        case inspectionFailed(WorkspaceAnchoredFileSystemError)
    }

    static func removeArtifact(
        _ target: ArtifactRemovalTarget,
        context: ArtifactRemovalContext,
        unlinkCall: InjectedCall
    ) -> WorkspaceFileWriteArtifactState {
        removeArtifactResult(
            target, context: context, unlinkCall: unlinkCall, syncCall: .syncCleanupDirectory
        ).state
    }

    static func removeArtifactResult(
        _ target: ArtifactRemovalTarget,
        context: ArtifactRemovalContext,
        unlinkCall: InjectedCall,
        syncCall: InjectedCall
    ) -> ArtifactRemovalResult {
        guard let expectedIdentity = target.expectedIdentity else {
            return ArtifactRemovalResult(state: .removalIndeterminate(target.location), failureReason: .cleanupFailed)
        }
        let quarantined: QuarantinedArtifact
        let quarantineResult = quarantineArtifact(
            target, expectedIdentity: expectedIdentity, context: context, unlinkCall: unlinkCall
        )
        switch quarantineResult {
        case let .quarantined(artifact): quarantined = artifact
        case let .failed(failure): return failure
        }
        let candidates = [(quarantined.name, quarantined.location), (target.name, target.location)]
        if let unlinkFailure = unlinkQuarantinedArtifact(
            quarantined, target: target, expectedIdentity: expectedIdentity, candidates: candidates, context: context
        ) {
            return unlinkFailure
        }
        return verifyArtifactRemoved(
            quarantined: quarantined,
            candidates: candidates,
            expectedIdentity: expectedIdentity,
            context: context,
            syncCall: syncCall
        )
    }

    private static func quarantineArtifact(
        _ target: ArtifactRemovalTarget,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext,
        unlinkCall: InjectedCall
    ) -> QuarantineAttempt {
        let parent = context.parentDescriptor
        do {
            try context.chain.validateNamespace()
            try validateArtifactIdentity(
                parentDescriptor: parent,
                name: target.name,
                expectedIdentity: expectedIdentity
            )
        } catch {
            return .failed(ArtifactRemovalResult(
                state: .removalIndeterminate(target.location), failureReason: normalizedError(error)
            ))
        }

        let qName = ".plainsong-cleanup-\(UUID().uuidString).tmp"
        let currentState: () -> WorkspaceFileWriteArtifactState = {
            artifactState(
                named: target.name, location: target.location, expectedIdentity: expectedIdentity, context: context
            )
        }
        guard let qLocation = target.location.sibling(named: qName) else {
            return .failed(ArtifactRemovalResult(state: currentState(), failureReason: .cleanupFailed))
        }
        do {
            try context.hooks.check(unlinkCall)
            try context.chain.validateNamespace()
            try validateArtifactIdentity(
                parentDescriptor: parent,
                name: target.name,
                expectedIdentity: expectedIdentity
            )
            try context.hooks.check(.renameQuarantinedArtifactAfterValidation)
        } catch {
            return .failed(ArtifactRemovalResult(state: currentState(), failureReason: normalizedError(error)))
        }
        guard secureRename(parentDescriptor: parent, from: target.name, to: qName, flags: UInt32(RENAME_EXCL)) == 0
        else {
            return .failed(ArtifactRemovalResult(state: currentState(), failureReason: .cleanupFailed))
        }
        return .quarantined(QuarantinedArtifact(name: qName, location: qLocation))
    }

    private static func unlinkQuarantinedArtifact(
        _ quarantined: QuarantinedArtifact,
        target: ArtifactRemovalTarget,
        expectedIdentity: WorkspaceFileSystemIdentity,
        candidates: [(name: String, location: WorkspaceFileSystemLocation)],
        context: ArtifactRemovalContext
    ) -> ArtifactRemovalResult? {
        do {
            try validateBeforeQuarantineUnlink(
                quarantined, target: target, expectedIdentity: expectedIdentity, context: context
            )
        } catch {
            return ArtifactRemovalResult(
                state: artifactState(
                    candidates: candidates, fallback: quarantined.location,
                    expectedIdentity: expectedIdentity, context: context
                ),
                failureReason: normalizedError(error)
            )
        }

        guard unlink(parentDescriptor: context.parentDescriptor, name: quarantined.name) == 0 else {
            return ArtifactRemovalResult(
                state: artifactState(
                    named: quarantined.name, location: quarantined.location,
                    expectedIdentity: expectedIdentity, context: context
                ),
                failureReason: .cleanupFailed
            )
        }
        return nil
    }

    private static func validateBeforeQuarantineUnlink(
        _ quarantined: QuarantinedArtifact,
        target: ArtifactRemovalTarget,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) throws {
        let parent = context.parentDescriptor
        try context.chain.validateNamespace()
        try validateArtifactIdentity(
            parentDescriptor: parent, name: quarantined.name, expectedIdentity: expectedIdentity
        )
        if let borrowedDescriptor = target.borrowedDescriptor {
            try verifyQuarantinedDescriptor(
                borrowedDescriptor, quarantined: quarantined, expectedIdentity: expectedIdentity, context: context
            )
        } else {
            let opened = try openFile(
                parentDescriptor: parent,
                leaf: quarantined.name,
                flags: O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            )
            try verifyQuarantinedDescriptor(
                opened.rawValue, quarantined: quarantined, expectedIdentity: expectedIdentity, context: context
            )
            opened.close()
        }
    }

    private static func verifyQuarantinedDescriptor(
        _ checkFD: Int32,
        quarantined: QuarantinedArtifact,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) throws {
        guard try regularFileMetadata(descriptor: checkFD).identity == expectedIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try context.hooks.check(.unlinkQuarantinedArtifact)
        try context.chain.validateNamespace()
        try validateArtifactIdentity(
            parentDescriptor: context.parentDescriptor, name: quarantined.name, expectedIdentity: expectedIdentity
        )
        guard try regularFileMetadata(descriptor: checkFD).identity == expectedIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try context.hooks.check(.unlinkQuarantinedArtifactAfterValidation)
    }

    private static func verifyArtifactRemoved(
        quarantined: QuarantinedArtifact,
        candidates: [(name: String, location: WorkspaceFileSystemLocation)],
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext,
        syncCall: InjectedCall
    ) -> ArtifactRemovalResult {
        let parent = context.parentDescriptor
        do {
            try context.chain.validateNamespace()
            try context.hooks.check(syncCall)
            try syncDirectory(parent)
            for (candName, candLoc) in candidates {
                switch observeArtifact(
                    parentDescriptor: parent, name: candName, expectedIdentity: expectedIdentity, context: context
                ) {
                case .matchesExpected:
                    return ArtifactRemovalResult(state: .retained(candLoc), failureReason: .cleanupFailed)
                case .missingOrDifferent:
                    continue
                case let .inspectionFailed(err):
                    return ArtifactRemovalResult(state: .removalIndeterminate(quarantined.location), failureReason: err)
                }
            }
            return ArtifactRemovalResult(state: .none, failureReason: nil)
        } catch {
            return ArtifactRemovalResult(
                state: .removalIndeterminate(quarantined.location), failureReason: normalizedError(error)
            )
        }
    }

    private static func validateArtifactIdentity(
        parentDescriptor: Int32,
        name: String,
        expectedIdentity: WorkspaceFileSystemIdentity
    ) throws {
        let entry = try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: name)
        guard entry.isRegularFile, entry.identity == expectedIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private static func observeArtifact(
        parentDescriptor: Int32,
        name: String,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) -> ArtifactIdentityObservation {
        do { try context.chain.validateNamespace() } catch { return .inspectionFailed(normalizedError(error)) }
        let result = Result { try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: name) }
        do { try context.chain.validateNamespace() } catch { return .inspectionFailed(normalizedError(error)) }
        switch result {
        case let .success(entry):
            return entry.isRegularFile && entry.identity == expectedIdentity ? .matchesExpected : .missingOrDifferent
        case let .failure(err):
            return normalizedError(err) == .missing
                ? .missingOrDifferent
                : .inspectionFailed(normalizedError(err))
        }
    }

    static func artifactState(
        named name: String,
        location: WorkspaceFileSystemLocation,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) -> WorkspaceFileWriteArtifactState {
        artifactState(
            candidates: [(name, location)],
            fallback: location,
            expectedIdentity: expectedIdentity,
            context: context
        )
    }

    static func artifactState(
        candidates: [(name: String, location: WorkspaceFileSystemLocation)],
        fallback: WorkspaceFileSystemLocation,
        expectedIdentity: WorkspaceFileSystemIdentity,
        context: ArtifactRemovalContext
    ) -> WorkspaceFileWriteArtifactState {
        for (name, loc) in candidates {
            switch observeArtifact(
                parentDescriptor: context.parentDescriptor,
                name: name,
                expectedIdentity: expectedIdentity,
                context: context
            ) {
            case .matchesExpected: return .retained(loc)
            case .missingOrDifferent: continue
            case .inspectionFailed: return .removalIndeterminate(fallback)
            }
        }
        return .removalIndeterminate(fallback)
    }
}
