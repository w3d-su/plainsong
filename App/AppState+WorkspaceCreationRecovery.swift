import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func performWorkspaceCreation(
        named name: String,
        kind: WorkspaceCreationKind,
        directoryID: WorkspaceFileNode.ID?
    ) {
        do {
            try validateWorkspaceMutationRecoveryStoresLoaded()
            guard workspaceMutationNamespaceDepth == 0 else { throw WorkspaceMutationError.operationAlreadyInProgress }
            guard workspaceImageAssetInsertionCount == 0 else { throw WorkspaceMutationError.imageInsertionInProgress }
            guard let tree = workspaceTree,
                  let rootAuthority = workspaceSearchRootAuthority,
                  workspaceInstalledCaptureGeneration == workspaceGeneration
            else { throw WorkspaceMutationError.unavailableWorkspaceDirectory }

            let directory = try workspaceCreationDirectory(
                directoryID: directoryID, tree: tree, rootAuthority: rootAuthority
            )
            let creationPlan = kind == .file
                ? try fileOperations.makeFileCreationPlan(
                    named: name, inDirectoryRelativePath: directory.relativePath,
                    rootAuthority: rootAuthority, expectingDirectory: directory.expectation
                )
                : try fileOperations.makeFolderCreationPlan(
                    named: name, inDirectoryRelativePath: directory.relativePath,
                    rootAuthority: rootAuthority, expectingDirectory: directory.expectation
                )
            try validateWorkspaceMutationDestinationOwnership(creationPlan.destination)

            try beginWorkspaceNamespaceMutation([] as [DocumentSession])
            var mutationEnded = false
            defer {
                if !mutationEnded {
                    endWorkspaceNamespaceMutation([] as [DocumentSession])
                    drainWorkspaceMutationRefreshIfNeeded()
                }
            }
            var recoveryIntent = try prepareWorkspaceCreationRecoveryIntent(plan: creationPlan, kind: kind)
            let recordArtifact: (WorkspacePreparedItemCreationArtifact) throws -> Void = { artifact in
                try self.recordWorkspaceCreatedArtifact(artifact, recoveryIntent: &recoveryIntent)
            }
            let outcome = kind == .file
                ? fileOperations.createFile(using: creationPlan, recordingCreatedArtifact: recordArtifact)
                : fileOperations.createFolder(using: creationPlan, recordingCreatedArtifact: recordArtifact)
            endWorkspaceNamespaceMutation([] as [DocumentSession])
            mutationEnded = true
            drainWorkspaceMutationRefreshIfNeeded()
            try finishWorkspaceCreation(outcome, recoveryIntent: recoveryIntent)
        } catch {
            present(error, title: "Workspace Operation Failed")
        }
    }

    func firstEditableNode(in node: WorkspaceFileNode) -> WorkspaceFileNode? {
        if node.isEditableMarkdown { return node }
        return node.children.lazy.compactMap(firstEditableNode(in:)).first
    }

    func installWorkspaceCreationRecovery(
        _ indeterminate: WorkspaceIndeterminateItemCreation,
        kind: WorkspaceCreationKind,
        recoveryID: UUID = UUID()
    ) {
        let recovery: WorkspaceMutationRecoveryContext = .creation(.init(
            id: recoveryID, destination: indeterminate.destination, kind: kind, parentExpectation: nil,
            isPlanned: false, expectedCreatedItem: indeterminate.createdExpectation,
            reason: indeterminate.reason, recoveryState: indeterminate.recoveryState,
            recoveryExpectation: indeterminate.recoveryExpectation,
            publicationSource: indeterminate.publicationSource,
            actualPublishedExpectation: indeterminate.actualPublishedExpectation
        ))
        do { try persistAndInstallWorkspaceMutationRecovery(recovery) }
        catch { workspaceMutationRecoveries[recoveryID] = recovery; present(error, title: "Could Not Preserve Workspace Recovery") }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func prepareWorkspaceCreationRecoveryIntent(
        plan: WorkspaceItemCreationPlan,
        kind: WorkspaceCreationKind
    ) throws -> WorkspaceCreationRecoveryContext {
        guard let stagingLocation = plan.stagingLocation else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(plan.destination.fileURL)
        }
        let parentAuth = try captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: plan.parentExpectation
        )
        let context = WorkspaceCreationRecoveryContext(
            id: UUID(), destination: plan.destination, kind: kind,
            parentExpectation: plan.parentExpectation,
            destinationParentBookmarkData: parentAuth.bookmarkData,
            destinationParentDisplayURL: parentAuth.displayURL,
            destinationLeafName: parentAuth.location.relativePath,
            destinationParentAuthorityExpectation: plan.parentExpectation,
            destinationParentAuthorityLocation: parentAuth.location,
            publicationState: .planned, isPlanned: true, expectedCreatedItem: nil,
            reason: .namespaceChanged, recoveryState: .none, recoveryExpectation: nil,
            publicationSource: stagingLocation, actualPublishedExpectation: nil
        )
        try persistWorkspaceMutationRecoveryIntent(.creation(context))
        return context
    }

    func recordWorkspaceCreatedArtifact(
        _ artifact: WorkspacePreparedItemCreationArtifact,
        recoveryIntent: inout WorkspaceCreationRecoveryContext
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

    func finishWorkspaceCreation(
        _ outcome: WorkspaceItemCreationOutcome,
        recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        switch outcome {
        case let .notCreated(failure):
            var context = recoveryIntent
            context.isPlanned = false; context.expectedCreatedItem = nil; context.reason = failure
            context.recoveryState = .none; context.recoveryExpectation = nil; context.actualPublishedExpectation = nil
            try persistCreationOrInstall(context)
            do { try releaseWorkspaceMutationRecovery(id: context.id, knownRecovery: .creation(context)) }
            catch { installCreationRecoveryContext(context); throw error }
            throw WorkspaceMutationError.operationFailed(failure, context.destination.fileURL)

        case let .createdAndDurable(created):
            var context = recoveryIntent
            context.isPlanned = false; context.expectedCreatedItem = created.expectation
            context.reason = .namespaceChanged; context.recoveryState = .none
            context.recoveryExpectation = nil; context.actualPublishedExpectation = nil
            do {
                context = try resolveWorkspaceCreationAuthorities(context)
                try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
                context.publicationState = .committed
                try persistCreationOrInstall(context)
                context = try resolveWorkspaceCreationAuthorities(context)
                guard context.publicationState == .committed else {
                    throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, .namespaceChanged)
                }
                try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
                let prepared = try prepareWorkspaceCreationActivationIfNeeded(context, expecting: created.expectation)
                context = try resolveWorkspaceCreationAuthorities(context)
                try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
                if let prepared { commitAnchoredFileSessionActivation(prepared) }
                try releaseWorkspaceMutationRecovery(id: context.id, knownRecovery: .creation(context))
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
            do { try persistAndInstallWorkspaceMutationRecovery(.creation(context)) }
            catch { installCreationRecoveryContext(context); throw error }
            refreshWorkspaceMutationReconciliationPrompt()
            throw WorkspaceMutationError.indeterminateOperation(indeterminate.destination.fileURL, indeterminate.reason)
        }
    }

    func resolveWorkspaceCreationAuthorities(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceCreationRecoveryContext {
        guard let record = workspaceMutationOperationRecoveryRecords[installedContext.id],
              case .creation = record.payload
        else {
            var unavailable = installedContext
            unavailable.destinationParentAuthorityLocation = nil
            unavailable.createdItemAuthorityLocation = nil
            workspaceMutationRecoveries[unavailable.id] = .creation(unavailable)
            return unavailable
        }
        let restored = restoreRecordBookmarkLocators(record)
        if restored.didUpdate {
            try workspaceMutationOperationRecoveryStore.upsert(restored.record)
            workspaceMutationOperationRecoveryRecords[restored.record.id] = restored.record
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
        workspaceMutationRecoveries[updated.id] = .creation(updated)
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
            else {
                throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
            }
            context.isPlanned = false; context.recoveryState = .none
            context.recoveryExpectation = nil; context.publicationState = .committed
            try persistWorkspaceMutationRecoveryUpdate(.creation(context))
        case .committed:
            break
        }
        context = try resolveWorkspaceCreationAuthorities(context)
        guard context.publicationState == .committed, let expectation = context.expectedCreatedItem else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
        try requirePublishedWorkspaceCreation(context, expecting: expectation)
        let prepared: PreparedAnchoredFileSessionActivation?
        do { prepared = try prepareWorkspaceCreationActivationIfNeeded(context, expecting: expectation) }
        catch {
            workspaceMutationRecoveries[context.id] = .creation(context)
            refreshWorkspaceMutationReconciliationPrompt()
            throw error
        }
        context = try resolveWorkspaceCreationAuthorities(context)
        try requirePublishedWorkspaceCreation(context, expecting: expectation)
        if let prepared { commitAnchoredFileSessionActivation(prepared) }
        try releaseWorkspaceMutationRecovery(id: context.id, knownRecovery: .creation(context))
        refreshWorkspaceMutationReconciliationPrompt()
        refreshWorkspaceAfterFileSystemChange()
        return .creation
    }

    func prepareWorkspaceCreationActivationIfNeeded(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) throws -> PreparedAnchoredFileSessionActivation? {
        guard context.kind == .file, FileKind(url: context.destination.fileURL) != nil else { return nil }
        let preparedRead = try prepareEditorImageAssetDocumentRead(
            fileStore: fileStore, at: context.destination, expecting: expectation.identity
        )
        return try prepareAnchoredFileSessionActivation(
            file: preparedRead.result.file, at: context.destination,
            metadata: preparedRead.result.metadata, sha256Digest: preparedRead.result.sha256Digest,
            preparedImageAssetAuthority: preparedRead.preparedAuthority, excludingRecoveryID: context.id
        )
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
                  !context.destinationParentAuthorityIsUnresolved, let destAuth = context.destinationParentAuthorityLocation,
                  creationEntryAddress(destAuth, matches: context.destination, parentExpectation: parentExp)
            else { return false }
            return [context.destination, context.publicationSource, context.recoveryState.location]
                .compactMap { $0 }.allSatisfy(creationCandidateIsMissing)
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

    private func provenTwice(_ check: () -> Bool) -> Bool { check() && check() }

    private func creationPublicationAuthorityIsProven(
        _ context: WorkspaceCreationRecoveryContext, expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        guard let source = context.publicationSource, let parentExp = context.parentExpectation,
              context.destinationParentAuthorityExpectation == parentExp,
              !context.destinationParentAuthorityIsUnresolved, let destAuth = context.destinationParentAuthorityLocation,
              !context.createdItemAuthorityIsUnresolved, let itemAuth = context.createdItemAuthorityLocation,
              (context.kind == .file ? expectation.kind == .regularFile : expectation.kind == .directory),
              creationEntryAddress(destAuth, matches: context.destination, parentExpectation: parentExp),
              creationEntryAddress(itemAuth, matches: context.destination, parentExpectation: parentExp),
              workspaceMutationExactExpectationState(at: context.destination, expecting: expectation, parentExpectation: parentExp) == .expected,
              workspaceMutationExactExpectationState(at: itemAuth, expecting: expectation, parentExpectation: parentExp) == .expected,
              workspaceMutationExactExpectationState(at: source, expecting: expectation, parentExpectation: source.rootAuthority.directoryMutationExpectation) == .missing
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
        do { _ = try WorkspaceNoFollowItemInspector.inspect(at: location); return false }
        catch WorkspaceAnchoredFileSystemError.missing { return true }
        catch { return false }
    }

    private func captureMissingCreationItemAuthority(context: inout WorkspaceCreationRecoveryContext) {
        if let expected = context.expectedCreatedItem, let source = context.publicationSource,
           context.createdItemBookmarkData == nil
        {
            do {
                let auth = try captureWorkspaceMutationItemBookmarkAuthority(at: source.fileURL, expecting: expected)
                context.createdItemBookmarkData = auth.bookmarkData; context.createdItemDisplayURL = auth.displayURL
                context.createdItemAuthorityLocation = auth.location; context.publicationState = .prepared
            } catch {
                context.createdItemAuthorityLocation = nil; context.publicationState = .unknown
            }
        } else if context.expectedCreatedItem != nil, context.createdItemBookmarkData == nil {
            context.publicationState = .unknown
        }
    }

    private func persistCreationOrInstall(_ context: WorkspaceCreationRecoveryContext) throws {
        do { try persistWorkspaceMutationRecoveryIntent(.creation(context)) }
        catch { installCreationRecoveryContext(context); throw error }
    }

    private func installCreationRecoveryContext(_ context: WorkspaceCreationRecoveryContext) {
        workspaceMutationRecoveries[context.id] = .creation(context); refreshWorkspaceMutationReconciliationPrompt()
    }
}
