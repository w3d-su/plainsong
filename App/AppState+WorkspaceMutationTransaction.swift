import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func commitWorkspaceSessionRelocations(
        _ records: [WorkspaceSessionRelocationRecord],
        relocatedSessionPolicy: WorkspaceSessionLRUPolicy,
        preparedCommit: PreparedWorkspaceRelocationCommit
    ) {
        for record in records {
            registry.clearExactURLState(matching: record.oldURL)
        }
        registry.sessionPolicy = relocatedSessionPolicy
        for record in records {
            commitSingleSessionRelocation(record, preparedCommit: preparedCommit)
        }
        clearPromptsNotMatchingCurrentDocument(); restoreRecoveryPrompt(for: shownSession)
    }

    private func commitSingleSessionRelocation(
        _ record: WorkspaceSessionRelocationRecord, preparedCommit: PreparedWorkspaceRelocationCommit
    ) {
        let session = record.session
        let preparedAuthority = preparedCommit.imageAuthorities[ObjectIdentifier(session)]
        precondition(preparedAuthority != nil)
        relocateURLRecord(record, preparedAuthority: preparedAuthority)
        var windows = registry.connectedWindows
        if !windows.contains(where: { $0 === windowState }) { windows.append(windowState) }
        for window in windows {
            window.relocateFilePrompts(from: record.oldURL, to: record.newURL)
        }
        registry[session].writerInstallation = nil
        registry[session].anchoredFileBinding = .init(
            location: record.newLocation, identity: record.identity, sha256Digest: record.sha256Digest
        )
        registry[session].unanchoredOwnershipProof = nil
        registry[session].imageAssetAuthority = preparedAuthority.map(RetainedEditorImageAssetDocumentAuthority.init)
        session.relocate(to: record.newURL)
        notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: session)
        relocateWorkspaceMutationTextRecovery(for: session, to: record.newURL)
        if let res = record.urlRecord?.deferredExternalResolution {
            registry.setDeferredExternalResolution(res, for: record.newURL)
            registry[record.newURL].externalResolutionIntentCapture = .init(
                intent: res, sourceSnapshot: .init(source: session.text, revision: session.version),
                diskEventGeneration: currentExternalDiskEventGeneration(for: session)
            )
        }
    }

    private func relocateURLRecord(
        _ record: WorkspaceSessionRelocationRecord, preparedAuthority: PreparedEditorImageAssetDocumentAuthority?
    ) {
        if record.wasCached { registry.setWarmSession(record.session, at: record.newURL) }
        if let ret = record.retirement {
            registry[record.newURL].retiredSession = .init(
                canonicalURL: record.newURL, session: record.session, bindingIDs: ret.bindingIDs,
                awaitingInstallations: ret.awaitingInstallations,
                securityScopedAuthorityOwners: ret.securityScopedAuthorityOwners
            )
        }
        guard let urlRec = record.urlRecord else { return }
        if let hash = urlRec.lastKnownDiskHash { registry[record.newURL].lastKnownDiskHash = hash }
        if let date = urlRec
            .lastKnownDiskModificationDate { registry[record.newURL].lastKnownDiskModificationDate = date }
        if let text = urlRec.pendingExternalText { registry.setPendingExternalText(text, for: record.newURL) }
        if let obs = urlRec.pendingExternalFileVersion {
            let file = MarkdownFile(
                url: record.newURL, text: obs.file.text, fileKind: FileKind(url: record.newURL) ?? obs.file.fileKind
            )
            registry.setPendingExternalFileVersion(.init(
                location: record.newLocation, file: file, identity: obs.identity,
                sha256Digest: obs.sha256Digest, preparedImageAssetAuthority: preparedAuthority
            ), for: record.newURL)
        }
        if urlRec.isDetached { registry.setDetached(true, for: record.newURL) }
    }

    func finishWorkspaceTrash(_ records: [WorkspaceTrashSessionRecord]) {
        var detached: [WorkspaceTrashSessionRecord] = []; var removedCurrent = false
        for record in records {
            let session = record.session
            discardEditorImageAssetDocumentAuthority(for: session)
            if session.version != record.initialVersion || session.isDirty || hasPendingEditorSource(for: session) {
                presentError(title: "Could Not Preserve Recovery Copy") {
                    try persistWorkspaceMutationTextRecovery(for: session)
                }
                markSessionDetachedFromMissingFile(session, url: record.oldURL); detached.append(record); continue
            }
            _ = clearWorkspaceMutationTextRecovery(for: session)
            removedCurrent = removedCurrent || session === shownSession
            discardRetiredEditorDocumentSession(session, canonicalURL: record.oldURL)
            clearSessionState(for: session, fallbackURL: record.oldURL)
        }
        if let cur = detached.first(where: { $0.session === shownSession }) {
            markSessionDetachedFromMissingFile(cur.session, url: cur.oldURL)
        } else if let rec = detached.first {
            setCurrentDocument(rec.session); markSessionDetachedFromMissingFile(rec.session, url: rec.oldURL)
        } else if removedCurrent { setCurrentDocument(DocumentSession()) }
    }

    func resumeWorkspaceRelocationWork(_ records: [WorkspaceSessionRelocationRecord]) {
        for rec in records {
            resumeSessionMutationWork(
                rec.session, deferredResolution: rec.urlRecord?.deferredExternalResolution,
                hadInspection: rec.hadExternalDiskInspection, skipIfDetached: false
            )
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    func resumeWorkspaceTrashWork(_ records: [WorkspaceTrashSessionRecord]) {
        for rec in records where resumeSessionMutationWork(
            rec.session, deferredResolution: rec.deferredExternalResolution,
            hadInspection: rec.hadExternalDiskInspection, skipIfDetached: true
        ) {
            finishRetiredEditorDocumentSessionIfPossible(for: rec.session)
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    @discardableResult
    private func resumeSessionMutationWork(
        _ session: DocumentSession, deferredResolution: DeferredExternalChangeResolution?,
        hadInspection: Bool, skipIfDetached: Bool
    ) -> Bool {
        guard !registry[session].hasIndeterminateMutation, let stateURL = sessionStateURL(for: session),
              !skipIfDetached || !(registry.exactURLRecord(matching: stateURL)?.isDetached ?? false)
        else { return false }
        if let res = registry.exactURLRecord(matching: stateURL)?.deferredExternalResolution ?? deferredResolution {
            registry[stateURL].externalResolutionIntentCapture = .init(
                intent: res, sourceSnapshot: .init(source: session.text, revision: session.version),
                diskEventGeneration: currentExternalDiskEventGeneration(for: session)
            )
            restartExternalResolutionIfNeeded(for: session)
        } else if hadInspection { handleExternalChange(for: session, advancingDiskEvent: false) }
        if session.isDirty { scheduleAutosave(for: session) }
        return true
    }

    func recordWorkspaceTrashCleanupState(_ cleanupState: WorkspaceTrashStagingCleanupState) {
        guard case let .removalIndeterminate(location) = cleanupState else { return }
        if !registry.workspaceTrashCleanupNotices.contains(where: { $0.stagingLocation == location }) {
            let notice = WorkspaceTrashCleanupNotice(stagingLocation: location)
            registry.workspaceTrashCleanupNotices.append(notice)
            KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
        }
        let dir = WorkspaceAnchoredItemTrasher.stagingDirectory(containing: location) ?? location
        present(
            MutErr.trashStagingCleanupRequired(dir.fileURL),
            title: "Trash Cleanup Needs Attention",
            for: shownSession
        )
    }

    func forgetWorkspaceTrashCleanupNotices(stagedAt stagedLocation: FSLocation) {
        let removedDir = WorkspaceAnchoredItemTrasher.stagingDirectory(containing: stagedLocation) ?? stagedLocation
        let ids = Set(registry.workspaceTrashCleanupNotices.filter {
            (WorkspaceAnchoredItemTrasher.stagingDirectory(containing: $0.stagingLocation) ?? $0.stagingLocation) ==
                removedDir
        }.map(\.id))
        guard !ids.isEmpty else { return }
        registry.workspaceTrashCleanupNotices.removeAll { ids.contains($0.id) }
        ids.forEach { KeyWindowRouter.shared.forgetNotice($0) }
    }
}
