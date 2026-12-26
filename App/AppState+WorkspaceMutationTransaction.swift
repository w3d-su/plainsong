import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func prepareWorkspaceRelocationCommit(
        plan: WorkspaceRelocationPlan,
        relocation: WorkspaceItemRelocation
    ) throws -> PreparedWorkspaceRelocationCommit {
        guard relocation.source == plan.source,
              relocation.destination == plan.destination,
              relocation.expectation == plan.expectation
        else { throw WorkspaceMutationError.unexpectedDestination(relocation.destination.fileURL) }
        var authorities: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for record in plan.records {
            authorities[ObjectIdentifier(record.session)] = try prepareEditorImageAssetDocumentAuthority(
                at: record.newLocation, expecting: record.identity
            )
        }
        return PreparedWorkspaceRelocationCommit(imageAuthorities: authorities)
    }

    func finishWorkspaceRelocation(
        _ outcome: WorkspaceItemMutationOutcome<PreparedWorkspaceRelocationCommit>,
        plan: WorkspaceRelocationPlan,
        recoveryIntent: WorkspaceRelocationRecoveryContext
    ) throws {
        switch outcome {
        case let .notMoved(failure):
            func cleanup(_ base: WorkspaceRelocationRecoveryContext) {
                var c = base; c.reason = failure; installWorkspaceRelocationCleanupRecovery(c)
            }
            try ensureMutationRecoveryTextDurableOrFallback(
                .relocation(recoveryIntent),
                onFallback: { cleanup(recoveryIntent) },
                indeterminateURL: plan.source.fileURL, indeterminateFailure: failure
            )
            let verified: WorkspaceRelocationRecoveryContext
            do { verified = try workspaceRelocationContextProvingPhaseTarget(recoveryIntent) }
            catch {
                cleanup(recoveryIntent)
                throw WorkspaceMutationError.indeterminateOperation(plan.source.fileURL, failure)
            }
            try finalizeAndRemoveMutationRecovery(
                id: recoveryIntent.id, verifiedRecovery: .relocation(verified),
                onCleanupFailure: { cleanup(verified) },
                indeterminateURL: plan.source.fileURL, indeterminateFailure: failure
            )
            clearResolvedWorkspaceMutationTextRecovery(for: plan.records.map(\.session))
            throw WorkspaceMutationError.operationFailed(failure, plan.source.fileURL)

        case let .movedAndDurable(relocation, preparedCommit):
            guard relocation.source == plan.source,
                  relocation.destination == plan.destination,
                  relocation.expectation == plan.expectation
            else {
                installWorkspaceRelocationRecovery(recoveryIntent, reason: .namespaceChanged, actualMovedExpectation: nil)
                throw WorkspaceMutationError.unexpectedDestination(relocation.destination.fileURL)
            }
            func cleanup(_ base: WorkspaceRelocationRecoveryContext) {
                var c = base; c.reason = .namespaceChanged; installWorkspaceRelocationCleanupRecovery(c)
            }
            try ensureMutationRecoveryTextDurableOrFallback(
                .relocation(recoveryIntent),
                onFallback: {
                    self.installWorkspaceRelocationRecovery(recoveryIntent, reason: .namespaceChanged, actualMovedExpectation: nil)
                },
                indeterminateURL: relocation.destination.fileURL, indeterminateFailure: .namespaceChanged
            )
            var committed = recoveryIntent
            committed.sessionCommitState = .committed
            do { try persistWorkspaceMutationRecoveryIntent(.relocation(committed)) }
            catch {
                installWorkspaceRelocationRecovery(recoveryIntent, reason: .namespaceChanged, actualMovedExpectation: nil)
                throw WorkspaceMutationError.indeterminateOperation(relocation.destination.fileURL, .namespaceChanged)
            }
            commitWorkspaceSessionRelocations(
                plan.records, relocatedSessionPolicy: plan.relocatedSessionPolicy, preparedCommit: preparedCommit
            )
            let verified: WorkspaceRelocationRecoveryContext
            do { verified = try workspaceRelocationContextProvingPhaseTarget(committed) }
            catch {
                cleanup(committed)
                throw WorkspaceMutationError.indeterminateOperation(relocation.destination.fileURL, .namespaceChanged)
            }
            try ensureMutationRecoveryTextDurableOrFallback(
                .relocation(verified),
                onFallback: { cleanup(verified) },
                indeterminateURL: relocation.destination.fileURL, indeterminateFailure: .namespaceChanged
            )
            try finalizeAndRemoveMutationRecovery(
                id: recoveryIntent.id, verifiedRecovery: .relocation(verified),
                onCleanupFailure: { cleanup(verified) },
                indeterminateURL: relocation.destination.fileURL, indeterminateFailure: .namespaceChanged
            )

        case let .movedButIndeterminate(indeterminate):
            installWorkspaceRelocationRecovery(
                recoveryIntent, reason: indeterminate.reason,
                actualMovedExpectation: indeterminate.actualMovedExpectation
            )
            throw WorkspaceMutationError.indeterminateOperation(
                indeterminate.relocation.destination.fileURL, indeterminate.reason
            )
        }
    }

    func workspaceRelocationContextProvingPhaseTarget(
        _ context: WorkspaceRelocationRecoveryContext
    ) throws -> WorkspaceRelocationRecoveryContext {
        let resolved = try resolveRelocationAuthorities(context)
        guard workspaceRelocationPhaseTargetIsProven(resolved.context) else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
        return resolved.context
    }

    func commitWorkspaceSessionRelocations(
        _ records: [WorkspaceSessionRelocationRecord],
        relocatedSessionPolicy: WorkspaceSessionLRUPolicy,
        preparedCommit: PreparedWorkspaceRelocationCommit
    ) {
        for record in records {
            if let key = registry.warmSessionURLs.first(where: { exactFileURLSpellingMatches($0, record.oldURL) }) {
                registry.setWarmSession(nil, at: key)
            }
            removeExactURLValue(in: &retiredEditorDocumentSessions, at: record.oldURL)
            removeExactURLValue(in: &lastKnownDiskHashes, at: record.oldURL)
            removeExactURLValue(in: &lastKnownDiskModificationDates, at: record.oldURL)
            removeExactURLValue(in: &pendingExternalTexts, at: record.oldURL)
            removeExactURLValue(in: &pendingExternalFileVersions, at: record.oldURL)
            removeExactURLValue(in: &deferredExternalChangeResolutions, at: record.oldURL)
            removeExactURLValue(in: &externalResolutionIntentCaptures, at: record.oldURL)
            detachedSessionURLs = Set(detachedSessionURLs.filter { !exactFileURLSpellingMatches($0, record.oldURL) })
        }
        sessionPolicy = relocatedSessionPolicy
        for record in records {
            commitSingleSessionRelocation(record, preparedCommit: preparedCommit)
        }
        clearPromptsNotMatchingCurrentDocument()
        restoreRecoveryPrompt(for: shownSession)
    }

    func resumeWorkspaceRelocationWork(_ records: [WorkspaceSessionRelocationRecord]) {
        for record in records {
            resumeSessionMutationWork(
                record.session,
                deferredResolution: record.deferredExternalResolution,
                hadInspection: record.hadExternalDiskInspection,
                skipIfDetached: false
            )
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    func finishWorkspaceTrash(_ records: [WorkspaceTrashSessionRecord]) {
        var detached: [WorkspaceTrashSessionRecord] = []
        var removedCurrent = false
        for record in records {
            let session = record.session
            discardEditorImageAssetDocumentAuthority(for: session)
            if session.version != record.initialVersion || session.isDirty || hasPendingEditorSource(for: session) {
                do { try persistWorkspaceMutationTextRecovery(for: session) }
                catch { present(error, title: "Could Not Preserve Recovery Copy") }
                markSessionDetachedFromMissingFile(session, url: record.oldURL)
                detached.append(record)
                continue
            }
            _ = clearWorkspaceMutationTextRecovery(for: session)
            removedCurrent = removedCurrent || session === shownSession
            discardRetiredEditorDocumentSession(session, canonicalURL: record.oldURL)
            clearSessionState(for: session, fallbackURL: record.oldURL)
        }
        if let current = detached.first(where: { $0.session === shownSession }) {
            markSessionDetachedFromMissingFile(current.session, url: current.oldURL)
        } else if let recovery = detached.first {
            setCurrentDocument(recovery.session)
            markSessionDetachedFromMissingFile(recovery.session, url: recovery.oldURL)
        } else if removedCurrent {
            setCurrentDocument(DocumentSession())
        }
    }

    func resumeWorkspaceTrashWork(_ records: [WorkspaceTrashSessionRecord]) {
        for record in records {
            if resumeSessionMutationWork(
                record.session,
                deferredResolution: record.deferredExternalResolution,
                hadInspection: record.hadExternalDiskInspection,
                skipIfDetached: true
            ) {
                finishRetiredEditorDocumentSessionIfPossible(for: record.session)
            }
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    func recordWorkspaceTrashCleanupState(_ cleanupState: WorkspaceTrashStagingCleanupState) {
        guard case let .removalIndeterminate(location) = cleanupState else { return }
        if !workspaceTrashCleanupNotices.contains(where: { $0.stagingLocation == location }) {
            let notice = WorkspaceTrashCleanupNotice(stagingLocation: location)
            workspaceTrashCleanupNotices.append(notice)
            KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
        }
        let dir = WorkspaceAnchoredItemTrasher.stagingDirectory(containing: location) ?? location
        present(WorkspaceMutationError.trashStagingCleanupRequired(dir.fileURL), title: "Trash Cleanup Needs Attention", for: shownSession)
    }

    func forgetWorkspaceTrashCleanupNotices(stagedAt stagedLocation: WorkspaceFileSystemLocation) {
        let removedDir = WorkspaceAnchoredItemTrasher.stagingDirectory(containing: stagedLocation) ?? stagedLocation
        let forgotten = workspaceTrashCleanupNotices.filter {
            (WorkspaceAnchoredItemTrasher.stagingDirectory(containing: $0.stagingLocation) ?? $0.stagingLocation) == removedDir
        }
        guard !forgotten.isEmpty else { return }
        let ids = Set(forgotten.map(\.id))
        workspaceTrashCleanupNotices.removeAll { ids.contains($0.id) }
        for id in ids { KeyWindowRouter.shared.forgetNotice(id) }
    }

    private func commitSingleSessionRelocation(
        _ record: WorkspaceSessionRelocationRecord,
        preparedCommit: PreparedWorkspaceRelocationCommit
    ) {
        let session = record.session
        let id = ObjectIdentifier(session)
        let preparedAuthority = preparedCommit.imageAuthorities[id]
        precondition(preparedAuthority != nil)

        if record.wasCached { registry.setWarmSession(session, at: record.newURL) }
        if let retirement = record.retirement {
            retiredEditorDocumentSessions[record.newURL] = RetiredEditorDocumentSession(
                canonicalURL: record.newURL, session: session, bindingIDs: retirement.bindingIDs,
                awaitingInstallations: retirement.awaitingInstallations,
                securityScopedAuthorityOwners: retirement.securityScopedAuthorityOwners
            )
        }
        if let hash = record.knownDiskHash { lastKnownDiskHashes[record.newURL] = hash }
        if let date = record.knownDiskModificationDate { lastKnownDiskModificationDates[record.newURL] = date }
        if let text = record.pendingExternalText { pendingExternalTexts[record.newURL] = text }
        if let obs = record.pendingExternalFileVersion {
            pendingExternalFileVersions[record.newURL] = ObservedRetainedFileVersion(
                location: record.newLocation,
                file: MarkdownFile(url: record.newURL, text: obs.file.text, fileKind: FileKind(url: record.newURL) ?? obs.file.fileKind),
                identity: obs.identity, sha256Digest: obs.sha256Digest,
                preparedImageAssetAuthority: preparedAuthority
            )
        }
        if record.wasDetached { detachedSessionURLs.insert(record.newURL) }

        var windows = registry.connectedWindows
        if !windows.contains(where: { $0 === windowState }) { windows.append(windowState) }
        for window in windows {
            if window.externalChangePrompt.map({ exactFileURLSpellingMatches($0.fileURL, record.oldURL) }) == true {
                window.externalChangePrompt = ExternalChangePrompt(fileURL: record.newURL)
            }
            if window.missingFilePrompt.map({ exactFileURLSpellingMatches($0.fileURL, record.oldURL) }) == true {
                window.missingFilePrompt = MissingFilePrompt(fileURL: record.newURL)
            }
        }

        editorWriterInstallations[id] = nil
        anchoredSessionFileBindings[id] = AnchoredWorkspaceSessionFileBinding(
            location: record.newLocation, identity: record.identity, sha256Digest: record.sha256Digest
        )
        unanchoredManagedSessionOwnershipProofs[id] = nil
        editorImageAssetDocumentAuthorities[id] = preparedAuthority.map(RetainedEditorImageAssetDocumentAuthority.init)
        session.relocate(to: record.newURL)
        notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: session)
        relocateWorkspaceMutationTextRecovery(for: session, to: record.newURL)
        if let resolution = record.deferredExternalResolution {
            deferredExternalChangeResolutions[record.newURL] = resolution
            externalResolutionIntentCaptures[record.newURL] = ExternalResolutionIntentCapture(
                intent: resolution,
                sourceSnapshot: EditorDocumentSourceSnapshot(source: session.text, revision: session.version),
                diskEventGeneration: currentExternalDiskEventGeneration(for: session)
            )
        }
    }

    @discardableResult
    private func resumeSessionMutationWork(
        _ session: DocumentSession,
        deferredResolution: DeferredExternalChangeResolution?,
        hadInspection: Bool,
        skipIfDetached: Bool
    ) -> Bool {
        let id = ObjectIdentifier(session)
        guard !indeterminateWorkspaceMutationSessions.contains(id),
              let stateURL = sessionStateURL(for: session),
              !skipIfDetached || !detachedSessionURLs.contains(where: { exactFileURLSpellingMatches($0, stateURL) })
        else { return false }
        if let resolution = exactURLValue(in: deferredExternalChangeResolutions, at: stateURL) ?? deferredResolution {
            externalResolutionIntentCaptures[stateURL] = ExternalResolutionIntentCapture(
                intent: resolution,
                sourceSnapshot: EditorDocumentSourceSnapshot(source: session.text, revision: session.version),
                diskEventGeneration: currentExternalDiskEventGeneration(for: session)
            )
            restartExternalResolutionIfNeeded(for: session)
        } else if hadInspection {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        if session.isDirty { scheduleAutosave(for: session) }
        return true
    }
}
