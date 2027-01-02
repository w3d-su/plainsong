import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func performWorkspaceCreation(named name: String, kind: WorkspaceCreationKind, directoryID: WorkspaceFileNode.ID?) {
        do {
            try validateWorkspaceMutationRecoveryStoresLoaded()
            guard registry.workspaceMutationNamespaceDepth == 0 else {
                throw WorkspaceMutationError.operationAlreadyInProgress
            }
            guard workspaceRootContext.workspaceImageAssetInsertionCount == 0 else {
                throw WorkspaceMutationError.imageInsertionInProgress
            }
            guard let tree = workspaceTree, let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
                  workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
            else { throw WorkspaceMutationError.unavailableWorkspaceDirectory }

            let dir = try workspaceCreationDirectory(directoryID: directoryID, tree: tree, rootAuthority: rootAuthority)
            let plan = kind == .file
                ? try registry.fileOperations.makeFileCreationPlan(
                    named: name, inDirectoryRelativePath: dir.relativePath,
                    rootAuthority: rootAuthority, expectingDirectory: dir.expectation
                )
                : try registry.fileOperations.makeFolderCreationPlan(
                    named: name, inDirectoryRelativePath: dir.relativePath,
                    rootAuthority: rootAuthority, expectingDirectory: dir.expectation
                )
            try validateWorkspaceCreationDestination(plan.destination, kind: kind)
            try beginWorkspaceNamespaceMutation([] as [DocumentSession])
            var mutationEnded = false
            defer {
                if !mutationEnded {
                    endWorkspaceNamespaceMutation([] as [DocumentSession])
                    drainWorkspaceMutationRefreshIfNeeded()
                }
            }
            var intent = try prepareWorkspaceCreationRecoveryIntent(plan: plan, kind: kind)
            let recordArtifact: (WorkspacePreparedItemCreationArtifact) throws -> Void = {
                try self.recordWorkspaceCreatedArtifact($0, recoveryIntent: &intent)
            }
            let outcome = kind == .file
                ? registry.fileOperations.createFile(using: plan, recordingCreatedArtifact: recordArtifact)
                : registry.fileOperations.createFolder(using: plan, recordingCreatedArtifact: recordArtifact)
            endWorkspaceNamespaceMutation([] as [DocumentSession])
            mutationEnded = true
            drainWorkspaceMutationRefreshIfNeeded()
            try finishWorkspaceCreation(outcome, recoveryIntent: intent)
        } catch { present(error, title: "Workspace Operation Failed") }
    }

    func installWorkspaceCreationRecovery(
        _ indeterminate: WorkspaceIndeterminateItemCreation, kind: WorkspaceCreationKind, recoveryID: UUID = UUID()
    ) {
        let recovery: WorkspaceMutationRecoveryContext = .creation(.init(
            id: recoveryID, destination: indeterminate.destination, kind: kind, parentExpectation: nil,
            isPlanned: false, expectedCreatedItem: indeterminate.createdExpectation,
            reason: indeterminate.reason, recoveryState: indeterminate.recoveryState,
            recoveryExpectation: indeterminate.recoveryExpectation,
            publicationSource: indeterminate.publicationSource,
            actualPublishedExpectation: indeterminate.actualPublishedExpectation
        ))
        do { try persistAndInstallWorkspaceMutationRecovery(recovery) } catch {
            registry.workspaceMutationRecoveries[recoveryID] = recovery
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func prepareWorkspaceCreationRecoveryIntent(
        plan: WorkspaceItemCreationPlan, kind: WorkspaceCreationKind
    ) throws -> WorkspaceCreationRecoveryContext {
        guard let staging = plan.stagingLocation else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(plan.destination.fileURL)
        }
        let parent = try captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: plan.parentExpectation
        )
        let context = WorkspaceCreationRecoveryContext(
            id: UUID(), destination: plan.destination, kind: kind, parentExpectation: plan.parentExpectation,
            destinationParentBookmarkData: parent.bookmarkData, destinationParentDisplayURL: parent.displayURL,
            destinationLeafName: parent.location.relativePath,
            destinationParentAuthorityExpectation: plan.parentExpectation,
            destinationParentAuthorityLocation: parent.location,
            publicationState: .planned, isPlanned: true, expectedCreatedItem: nil,
            reason: .namespaceChanged, recoveryState: .none, recoveryExpectation: nil,
            publicationSource: staging, actualPublishedExpectation: nil
        )
        try persistWorkspaceMutationRecoveryIntent(.creation(context))
        return context
    }

    func recordWorkspaceCreatedArtifact(
        _ artifact: WorkspacePreparedItemCreationArtifact, recoveryIntent: inout WorkspaceCreationRecoveryContext
    ) throws {
        var updated = recoveryIntent
        guard let publicationSource = updated.publicationSource, artifact.location == publicationSource else {
            throw WorkspaceMutationError.unexpectedDestination(artifact.location.fileURL)
        }
        let itemAuth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: artifact.location.fileURL, expecting: artifact.expectation
        )
        updated.expectedCreatedItem = artifact.expectation
        updated.recoveryState = .retained(artifact.location)
        updated.recoveryExpectation = artifact.expectation
        updated.publicationSource = artifact.location
        updated.createdItemBookmarkData = itemAuth.bookmarkData
        updated.createdItemDisplayURL = itemAuth.displayURL
        updated.createdItemAuthorityLocation = itemAuth.location
        updated.publicationState = .prepared
        recoveryIntent = updated
        try persistWorkspaceMutationRecoveryIntent(.creation(updated))
    }

    // swiftlint:disable:next function_body_length
    func finishWorkspaceCreation(
        _ outcome: WorkspaceItemCreationOutcome, recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        switch outcome {
        case let .notCreated(failure):
            var context = recoveryIntent
            context.isPlanned = false
            context.expectedCreatedItem = nil
            context.reason = failure
            context.recoveryState = .none
            context.recoveryExpectation = nil
            context.actualPublishedExpectation = nil
            try persistCreationOrInstall(context)
            do { try releaseWorkspaceMutationRecovery(id: context.id, knownRecovery: .creation(context)) } catch {
                installCreationRecoveryContext(context)
                throw error
            }
            throw WorkspaceMutationError.operationFailed(failure, context.destination.fileURL)

        case let .createdAndDurable(created):
            var context = recoveryIntent
            context.isPlanned = false
            context.expectedCreatedItem = created.expectation
            context.reason = .namespaceChanged
            context.recoveryState = .none
            context.recoveryExpectation = nil
            context.actualPublishedExpectation = nil
            do {
                context = try resolveWorkspaceCreationAuthorities(context)
                try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
                context.publicationState = .committed
                try persistCreationOrInstall(context)
                try commitVerifiedWorkspaceCreation(&context, expecting: created.expectation)
            } catch {
                installCreationRecoveryContext(context)
                throw error
            }

        case let .creationStateIndeterminate(indeterminate):
            guard indeterminate.destination == recoveryIntent.destination else {
                throw WorkspaceMutationError.unexpectedDestination(indeterminate.destination.fileURL)
            }
            var context = recoveryIntent
            context.isPlanned = false
            context.expectedCreatedItem = indeterminate.createdExpectation ?? recoveryIntent.expectedCreatedItem
            context.reason = indeterminate.reason
            context.recoveryState = indeterminate.recoveryState
            context.recoveryExpectation = indeterminate.recoveryExpectation ?? recoveryIntent.recoveryExpectation
            context.publicationSource = indeterminate.publicationSource ?? recoveryIntent.publicationSource
            let actual = indeterminate.actualPublishedExpectation ?? recoveryIntent.actualPublishedExpectation
            context.actualPublishedExpectation = actual == context.expectedCreatedItem ? nil : actual
            captureMissingCreationItemAuthority(context: &context)
            do { try persistAndInstallWorkspaceMutationRecovery(.creation(context)) } catch {
                installCreationRecoveryContext(context)
                throw error
            }
            refreshWorkspaceMutationReconciliationPrompt()
            throw WorkspaceMutationError.indeterminateOperation(indeterminate.destination.fileURL, indeterminate.reason)
        }
    }

    /// Re-resolves the two durable creation locators from the journal. Runtime locations are
    /// deliberately cleared when resolution fails; a recorded display URL never substitutes for
    /// bookmark authority at the terminal publication seam.
    func resolveWorkspaceCreationAuthorities(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceCreationRecoveryContext {
        guard let record = registry.workspaceMutationOperationRecoveryRecords[installedContext.id],
              case .creation = record.payload
        else {
            var unavailable = installedContext
            unavailable.destinationParentAuthorityLocation = nil
            unavailable.createdItemAuthorityLocation = nil
            registry.workspaceMutationRecoveries[unavailable.id] = .creation(unavailable)
            return unavailable
        }
        let restored = restoreRecordBookmarkLocators(record)
        if restored.didUpdate {
            try registry.workspaceMutationOperationRecoveryStore.upsert(restored.record)
            registry.workspaceMutationOperationRecoveryRecords[restored.record.id] = restored.record
        }
        guard case let .creation(durable) = restored.record.payload else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(installedContext.destination.fileURL)
        }
        var updated = installedContext
        updated.destinationParentBookmarkData = durable.destinationParentBookmarkData
        updated.destinationParentDisplayURL = durable.destinationParentDisplayURL
        updated.destinationLeafName = durable.destinationLeafName
        updated.destinationParentAuthorityExpectation = durable.destinationLocatorParentExpectation?.runtimeValue
        updated.destinationParentAuthorityLocation = restored.authorities.creationDestinationParentLocation
        updated.publicationState = switch durable.publicationPhase {
        case nil: .unknown
        case .planned?: .planned
        case .prepared?: .prepared
        case .committedCleanup?: .committed
        }
        updated.createdItemBookmarkData = durable.createdItemBookmarkData
        updated.createdItemDisplayURL = durable.createdItemDisplayURL
        updated.createdItemAuthorityLocation = restored.authorities.creationCreatedItemLocation
        registry.workspaceMutationRecoveries[updated.id] = .creation(updated)
        return updated
    }

    func reconcileWorkspaceCreation(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        var context = try resolveWorkspaceCreationAuthorities(installedContext)
        switch context.publicationState {
        case .unknown:
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        case .planned:
            guard workspaceCreationPlannedIntentIsEmpty(context) else {
                throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
            }
            try releaseWorkspaceMutationRecovery(id: context.id, knownRecovery: .creation(context))
            refreshWorkspaceAfterFileSystemChange()
            return .creation
        case .prepared:
            guard let expectation = context.expectedCreatedItem,
                  workspaceCreationPreparedPublicationIsProven(context, expecting: expectation)
            else { throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason) }
            context.isPlanned = false
            context.recoveryState = .none
            context.recoveryExpectation = nil
            context.publicationState = .committed
            try persistWorkspaceMutationRecoveryUpdate(.creation(context))
        case .committed:
            break
        }
        guard let expectation = context.expectedCreatedItem else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
        do { try commitVerifiedWorkspaceCreation(&context, expecting: expectation) } catch {
            installCreationRecoveryContext(context)
            throw error
        }
        refreshWorkspaceMutationReconciliationPrompt()
        refreshWorkspaceAfterFileSystemChange()
        return .creation
    }

    func requirePublishedWorkspaceCreation(
        _ context: WorkspaceCreationRecoveryContext, expecting expectation: WorkspaceItemMutationExpectation
    ) throws {
        guard workspaceCreationPublishedOutcomeIsProven(context, expecting: expectation) else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
    }

    func workspaceCreationPublishedOutcomeIsProven(
        _ context: WorkspaceCreationRecoveryContext, expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        provenTwice {
            context.expectedCreatedItem == expectation && context.actualPublishedExpectation == nil
                && (context.publicationState == .prepared || context.publicationState == .committed)
                && context.recoveryState == .none && context.recoveryExpectation == nil
                && creationPublicationAuthorityIsProven(context, expecting: expectation)
        }
    }

    func workspaceCreationPlannedIntentIsEmpty(_ context: WorkspaceCreationRecoveryContext) -> Bool {
        provenTwice {
            guard context.publicationState == .planned,
                  context.expectedCreatedItem == nil, context.createdItemBookmarkData == nil,
                  context.recoveryState == .none, context.recoveryExpectation == nil,
                  context.actualPublishedExpectation == nil,
                  let parentExp = context.parentExpectation, context.destinationParentAuthorityExpectation == parentExp,
                  !context.destinationParentAuthorityIsUnresolved,
                  let destAuth = context.destinationParentAuthorityLocation,
                  creationEntryAddress(destAuth, matches: context.destination, parentExpectation: parentExp)
            else { return false }
            return [context.destination, context.publicationSource, context.recoveryState.location]
                .compactMap(\.self).allSatisfy(creationCandidateIsMissing)
        }
    }

    func workspaceCreationPreparedPublicationIsProven(
        _ context: WorkspaceCreationRecoveryContext, expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        provenTwice {
            context.publicationState == .prepared && context.expectedCreatedItem == expectation
                && context.actualPublishedExpectation == nil
                && creationPublicationAuthorityIsProven(context, expecting: expectation)
        }
    }

    private func commitVerifiedWorkspaceCreation(
        _ context: inout WorkspaceCreationRecoveryContext, expecting expectation: WorkspaceItemMutationExpectation
    ) throws {
        context = try resolveWorkspaceCreationAuthorities(context)
        guard context.publicationState == .committed else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, .namespaceChanged)
        }
        try requirePublishedWorkspaceCreation(context, expecting: expectation)
        let prepared: PreparedAnchoredFileSessionActivation?
        if context.kind == .file, FileKind(url: context.destination.fileURL) != nil {
            let read = try prepareEditorImageAssetDocumentRead(
                fileStore: registry.fileStore, at: context.destination, expecting: expectation.identity
            )
            prepared = try prepareAnchoredFileSessionActivation(
                file: read.result.file, at: context.destination, metadata: read.result.metadata,
                sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority,
                excludingRecoveryID: context.id
            )
        } else { prepared = nil }
        context = try resolveWorkspaceCreationAuthorities(context)
        try requirePublishedWorkspaceCreation(context, expecting: expectation)
        if let prepared { commitAnchoredFileSessionActivation(prepared) }
        try releaseWorkspaceMutationRecovery(id: context.id, knownRecovery: .creation(context))
    }

    private func provenTwice(_ check: () -> Bool) -> Bool {
        check() && check()
    }

    private func creationPublicationAuthorityIsProven(
        _ context: WorkspaceCreationRecoveryContext, expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        guard let source = context.publicationSource, let parentExp = context.parentExpectation,
              context.destinationParentAuthorityExpectation == parentExp,
              !context.destinationParentAuthorityIsUnresolved,
              let destAuth = context.destinationParentAuthorityLocation,
              !context.createdItemAuthorityIsUnresolved, let itemAuth = context.createdItemAuthorityLocation,
              context.kind == .file ? expectation.kind == .regularFile : expectation.kind == .directory,
              creationEntryAddress(destAuth, matches: context.destination, parentExpectation: parentExp),
              creationEntryAddress(itemAuth, matches: context.destination, parentExpectation: parentExp),
              workspaceMutationExactExpectationState(
                  at: context.destination,
                  expecting: expectation,
                  parentExpectation: parentExp
              ) == .expected,
              workspaceMutationExactExpectationState(
                  at: itemAuth,
                  expecting: expectation,
                  parentExpectation: parentExp
              ) == .expected,
              workspaceMutationExactExpectationState(
                  at: source,
                  expecting: expectation,
                  parentExpectation: source.rootAuthority.directoryMutationExpectation
              ) == .missing
        else { return false }
        return true
    }

    private func creationEntryAddress(
        _ authority: WorkspaceFileSystemLocation, matches logical: WorkspaceFileSystemLocation,
        parentExpectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        workspaceMutationExactEntryAddressMatches(authority, logical)
            && (try? WorkspaceNoFollowItemInspector.inspectParent(of: authority)) == parentExpectation
    }

    private func creationCandidateIsMissing(_ location: WorkspaceFileSystemLocation) -> Bool {
        do {
            _ = try WorkspaceNoFollowItemInspector.inspect(at: location)
            return false
        } catch WorkspaceAnchoredFileSystemError.missing { return true } catch { return false }
    }

    private func captureMissingCreationItemAuthority(context: inout WorkspaceCreationRecoveryContext) {
        if let expected = context.expectedCreatedItem, let source = context.publicationSource,
           context.createdItemBookmarkData == nil
        {
            do {
                let auth = try captureWorkspaceMutationItemBookmarkAuthority(at: source.fileURL, expecting: expected)
                context.createdItemBookmarkData = auth.bookmarkData
                context.createdItemDisplayURL = auth.displayURL
                context.createdItemAuthorityLocation = auth.location
                context.publicationState = .prepared
            } catch {
                context.createdItemAuthorityLocation = nil
                context.publicationState = .unknown
            }
        } else if context.expectedCreatedItem != nil, context.createdItemBookmarkData == nil {
            context.publicationState = .unknown
        }
    }

    private func persistCreationOrInstall(_ context: WorkspaceCreationRecoveryContext) throws {
        do { try persistWorkspaceMutationRecoveryIntent(.creation(context)) } catch {
            installCreationRecoveryContext(context)
            throw error
        }
    }

    private func installCreationRecoveryContext(_ context: WorkspaceCreationRecoveryContext) {
        registry.workspaceMutationRecoveries[context.id] = .creation(context)
        refreshWorkspaceMutationReconciliationPrompt()
    }
}
