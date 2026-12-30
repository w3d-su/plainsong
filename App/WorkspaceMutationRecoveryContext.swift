import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

typealias FSLocation = WorkspaceFileSystemLocation
typealias FSRootAuthority = WorkspaceFileSystemRootAuthority
typealias ItemExp = WorkspaceItemMutationExpectation
typealias OpRecord = WorkspaceMutationOperationRecoveryRecord
typealias RecExp = WorkspaceMutationOperationRecoveryRecord.Expectation
typealias TextRecord = WorkspaceMutationTextRecoveryRecord
typealias MutErr = WorkspaceMutationError

enum WorkspaceMutationRecoveryOperation: Equatable { case creation, relocation, textRecovery, trash }
enum WorkspaceMutationRecoverySecondaryAction: Equatable { case keepEditorCopy, showEditorCopy, stopTracking }

struct WorkspaceMutationReconciliationPrompt: Equatable {
    let recoveryID: UUID, operation: WorkspaceMutationRecoveryOperation
    let sourceURL: URL, secondaryAction: WorkspaceMutationRecoverySecondaryAction
}

enum WorkspaceMutationSessionCommitState: Equatable {
    case unknown, pending, committed

    init(_ phase: OpRecord.SessionCommitPhase?) {
        self = switch phase {
        case nil: .unknown
        case .pendingSessionCommit?: .pending
        case .committedCleanup?: .committed
        }
    }

    var recordPhase: OpRecord.SessionCommitPhase? {
        switch self {
        case .unknown: nil
        case .pending: .pendingSessionCommit
        case .committed: .committedCleanup
        }
    }
}

enum WorkspaceCreationPublicationState: Equatable {
    case unknown, planned, prepared, committed

    init(_ phase: OpRecord.CreationPublicationPhase?) {
        self = switch phase {
        case nil: .unknown
        case .planned?: .planned
        case .prepared?: .prepared
        case .committedCleanup?: .committed
        }
    }

    var recordPhase: OpRecord.CreationPublicationPhase? {
        switch self {
        case .unknown: nil
        case .planned: .planned
        case .prepared: .prepared
        case .committed: .committedCleanup
        }
    }
}

struct WorkspaceCreationRecoveryContext {
    let id: UUID, destination: FSLocation
    var data: OpRecord.Creation, locations: [AppState.RecoveryLocatorSlot: FSLocation] = [:]

    var publicationState: WorkspaceCreationPublicationState {
        get { .init(data.publicationPhase) } set { data.publicationPhase = newValue.recordPhase }
    }

    var publicationSource: FSLocation? {
        data.publicationSourceRelativePath.flatMap { try? destination.rootAuthority.location(relativePath: $0) }
    }

    var recoveryLocation: FSLocation? {
        switch data.recoveryState {
        case let .removalIndeterminate(path), let .retained(path):
            try? destination.rootAuthority.location(relativePath: path)
        case .none, .unknown: nil
        }
    }
}

struct WorkspaceRelocationRecoveryContext {
    let id: UUID, source: FSLocation, destination: FSLocation
    var data: OpRecord.Relocation, locations: [AppState.RecoveryLocatorSlot: FSLocation] = [:]
    let records: [AppState.WorkspaceSessionRelocationRecord]; var remainingSessionIDs: Set<ObjectIdentifier>

    var sessionCommitState: WorkspaceMutationSessionCommitState {
        get { .init(data.sessionCommitPhase) } set { data.sessionCommitPhase = newValue.recordPhase }
    }
}

struct WorkspaceTrashRecoveryContext {
    let id: UUID, source: FSLocation
    var data: OpRecord.Trash, locations: [AppState.RecoveryLocatorSlot: FSLocation] = [:]
    var records: [AppState.WorkspaceTrashSessionRecord], remainingSessionIDs: Set<ObjectIdentifier>

    var sessionCommitState: WorkspaceMutationSessionCommitState {
        get { .init(data.sessionCommitPhase) } set { data.sessionCommitPhase = newValue.recordPhase }
    }

    var recoveryLocation: FSLocation? {
        data.recoveryRelativePath.flatMap { try? source.rootAuthority.location(relativePath: $0) }
    }

    var stagingCleanupLocation: FSLocation? {
        guard case let .removalIndeterminate(path) = data.cleanupState else { return nil }
        return try? source.rootAuthority.location(relativePath: path)
    }

    var actualStagedEntryLocation: FSLocation? {
        data.actualStagedEntryRecoveryRelativePath.flatMap { try? source.rootAuthority.location(relativePath: $0) }
    }
}

enum WorkspaceMutationRecoveryContext {
    case creation(WorkspaceCreationRecoveryContext), relocation(WorkspaceRelocationRecoveryContext)
    case trash(WorkspaceTrashRecoveryContext)
    case unavailable(record: OpRecord, failure: WorkspaceMutationOperationRecoveryError)

    var id: UUID {
        switch self {
        case let .creation(ctx): ctx.id
        case let .relocation(ctx): ctx.id
        case let .trash(ctx): ctx.id
        case let .unavailable(rec, _): rec.id
        }
    }

    var operation: WorkspaceMutationRecoveryOperation {
        switch self {
        case .creation: .creation
        case .relocation: .relocation
        case .trash: .trash
        case let .unavailable(rec, _): rec.operation
        }
    }

    var sourceURL: URL {
        switch self {
        case let .creation(ctx): ctx.destination.fileURL
        case let .relocation(ctx): ctx.source.fileURL
        case let .trash(ctx): ctx.source.fileURL
        case let .unavailable(rec, _): rec.sourceURL
        }
    }

    var remainingSessionIDs: Set<ObjectIdentifier> {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(ctx): ctx.remainingSessionIDs
        case let .trash(ctx): ctx.remainingSessionIDs
        }
    }

    var remainingSessions: [DocumentSession] {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(ctx): ctx.records.map(\.session)
            .filter { ctx.remainingSessionIDs.contains(ObjectIdentifier($0)) }
        case let .trash(ctx): ctx.records.map(\.session)
            .filter { ctx.remainingSessionIDs.contains(ObjectIdentifier($0)) }
        }
    }

    var retainedCandidateLocations: [FSLocation] {
        switch self {
        case let .creation(ctx):
            [ctx.destination, ctx.locations[.creationDestParent], ctx.recoveryLocation,
             ctx.publicationSource, ctx.locations[.creationItem]].compactMap(\.self)
        case let .relocation(ctx):
            [ctx.source, ctx.destination, ctx.locations[.relocSrcParent],
             ctx.locations[.relocDstParent], ctx.locations[.relocItem]].compactMap(\.self)
        case let .trash(ctx):
            [ctx.source, ctx.locations[.trashSrcParent], ctx.locations[.trashItem], ctx.recoveryLocation,
             ctx.locations[.reportedTrash], ctx.stagingCleanupLocation, ctx.actualStagedEntryLocation]
                .compactMap(\.self)
        case .unavailable: []
        }
    }

    var recordPayload: OpRecord.Payload {
        switch self {
        case let .creation(ctx): .creation(ctx.data)
        case let .relocation(ctx): .relocation(ctx.data)
        case let .trash(ctx): .trash(ctx.data)
        case let .unavailable(rec, _): rec.payload
        }
    }
}

enum WorkspaceReconciliationResult {
    case creation, relocation([AppState.WorkspaceSessionRelocationRecord])
    case trashFinished([AppState.WorkspaceTrashSessionRecord]), trashRestored([AppState.WorkspaceTrashSessionRecord])
}

enum WorkspaceMutationError: LocalizedError {
    case invalidName, workspaceRootIsImmutable, operationAlreadyInProgress, imageInsertionInProgress
    case unavailableWorkspaceDirectory, itemOutsideWorkspace(URL), staleWorkspaceSnapshot(URL)
    case unprovenSessionAuthority(URL), indeterminateSession(URL), unsavedChanges(URL)
    case sessionDestinationConflict(URL), trashStagingCleanupRequired(URL), unexpectedDestination(URL)
    case operationFailed(WorkspaceItemMutationFailure, URL), indeterminateOperation(URL, WorkspaceItemMutationFailure)

    var errorDescription: String? {
        switch self {
        case .invalidName: "The item name must be one filename without path traversal."
        case .workspaceRootIsImmutable: "The workspace root cannot be renamed, moved, or trashed from the sidebar."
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

@MainActor extension AppState {
    func commitWorkspaceSessionRelocations(
        _ records: [WorkspaceSessionRelocationRecord],
        relocatedSessionPolicy: WorkspaceSessionLRUPolicy,
        preparedCommit: PreparedWorkspaceRelocationCommit
    ) {
        let reg = registry
        for rec in records {
            for url in Array(reg.table.urls.keys) where url.matchesPath(rec.oldURL) {
                let wasDetached = reg[url].isDetached; var uRec = reg[url]
                uRec.warmSession = nil; uRec.retiredSession = nil; uRec.clearExternalState(); reg[url] = uRec
                if wasDetached { reg.table.clearCleanDetachedRecords(forStateURL: url) }
            }
        }
        reg.noteEditorReplaceAuthorityInputDidChange(); reg.sessionPolicy = relocatedSessionPolicy
        for rec in records {
            let ses = rec.session, imgAuth = preparedCommit.imageAuthorities[ObjectIdentifier(ses)]
            precondition(imgAuth != nil); relocateURLRecord(rec, preparedAuthority: imgAuth)
            for win in allPromptWindows() {
                if win.externalChangePrompt?.fileURL.matchesPath(rec.oldURL) == true {
                    win.externalChangePrompt = .init(fileURL: rec.newURL)
                }
                if win.missingFilePrompt?.fileURL.matchesPath(rec.oldURL) == true {
                    win.missingFilePrompt = .init(fileURL: rec.newURL)
                }
            }
            reg[ses].writerInstallation = nil
            reg[ses].anchoredFileBinding = .init(location: rec.newLocation, identity: rec.identity,
                                                 sha256Digest: rec.sha256Digest)
            reg[ses].unanchoredOwnershipProof = nil; reg[ses].imageAssetAuthority = imgAuth
            ses.relocate(to: rec.newURL); notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: ses)
            if var ctx = reg[ses].textRecoveryContext {
                ctx.originalURL = rec.newURL; ctx.fileKind = FileKind(url: rec.newURL) ?? ses.fileKind
                ctx.persistedRevision = nil; reg[ses].textRecoveryContext = ctx
                presentError(title: "Could Not Preserve Recovery Copy") {
                    try persistWorkspaceMutationTextRecovery(for: ses)
                }
            }
            if let res = rec.urlRecord?.deferredExternalResolution {
                reg.set(\.deferredExternalResolution, res, for: rec.newURL)
                reg[rec.newURL].externalResolutionIntentCapture = .init(
                    intent: res, sourceSnapshot: .init(source: ses.text, revision: ses.version),
                    diskEventGeneration: currentExternalDiskEventGeneration(for: ses)
                )
            }
        }
        clearPromptsNotMatchingCurrentDocument(); restoreRecoveryPrompt(for: shownSession)
    }

    private func relocateURLRecord(_ rec: WorkspaceSessionRelocationRecord, preparedAuthority: PrepImgAuth?) {
        let reg = registry, dst = rec.newURL
        if rec.wasCached { reg.setWarmSession(rec.session, at: dst) }
        if let ret = rec.retirement {
            reg[dst].retiredSession = .init(canonicalURL: dst, session: rec.session, bindingIDs: ret.bindingIDs,
                                            awaitingInstallations: ret.awaitingInstallations,
                                            securityScopedAuthorityOwners: ret.securityScopedAuthorityOwners)
        }
        guard let ur = rec.urlRecord else { return }
        if let hash = ur.lastKnownDiskHash { reg[dst].lastKnownDiskHash = hash }
        if let date = ur.lastKnownDiskModificationDate { reg[dst].lastKnownDiskModificationDate = date }
        if let text = ur.pendingExternalText { reg.set(\.pendingExternalText, text, for: dst) }
        if let obs = ur.pendingExternalFileVersion {
            let file = MarkdownFile(url: dst, text: obs.file.text, fileKind: FileKind(url: dst) ?? obs.file.fileKind)
            reg.set(\.pendingExternalFileVersion, .init(location: rec.newLocation, file: file,
                                                        identity: obs.identity, sha256Digest: obs.sha256Digest,
                                                        preparedImageAssetAuthority: preparedAuthority), for: dst)
        }
        if ur.isDetached { reg.setDetached(true, for: dst) }
    }

    func finishWorkspaceTrash(_ records: [WorkspaceTrashSessionRecord]) {
        var detached: [WorkspaceTrashSessionRecord] = [], removedCurrent = false
        for rec in records {
            let ses = rec.session; discardEditorImageAssetDocumentAuthority(for: ses)
            if ses.version != rec.initialVersion || ses.isDirty || hasPendingEditorSource(for: ses) {
                presentError(title: "Could Not Preserve Recovery Copy") {
                    try persistWorkspaceMutationTextRecovery(for: ses)
                }
                markSessionDetachedFromMissingFile(ses, url: rec.oldURL); detached.append(rec); continue
            }
            _ = clearWorkspaceMutationTextRecovery(for: ses); removedCurrent = removedCurrent || ses === shownSession
            discardRetiredEditorDocumentSession(ses, canonicalURL: rec.oldURL)
            clearSessionState(for: ses, fallbackURL: rec.oldURL)
        }
        if let cur = detached.first(where: { $0.session === shownSession }) {
            markSessionDetachedFromMissingFile(cur.session, url: cur.oldURL)
        } else if let rec = detached.first {
            setCurrentDocument(rec.session); markSessionDetachedFromMissingFile(rec.session, url: rec.oldURL)
        } else if removedCurrent { setCurrentDocument(DocumentSession()) }
    }

    func resumeWorkspaceRelocationWork(_ records: [WorkspaceSessionRelocationRecord]) {
        for rec in records {
            resumeSessionMutationWork(rec.session, deferred: rec.urlRecord?.deferredExternalResolution,
                                      hadInspection: rec.hadExternalDiskInspection, skipDetached: false)
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    func resumeWorkspaceTrashWork(_ records: [WorkspaceTrashSessionRecord]) {
        for rec in records where resumeSessionMutationWork(
            rec.session, deferred: rec.deferredExternalResolution,
            hadInspection: rec.hadExternalDiskInspection, skipDetached: true
        ) {
            finishRetiredEditorDocumentSessionIfPossible(for: rec.session)
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    @discardableResult private func resumeSessionMutationWork(
        _ ses: DocumentSession, deferred: DeferredExternalChangeResolution?, hadInspection: Bool, skipDetached: Bool
    ) -> Bool {
        guard !registry[ses].hasIndeterminateMutation, let url = sessionStateURL(for: ses),
              !skipDetached || !(registry.exactURLRecord(matching: url)?.isDetached ?? false) else { return false }
        if let res = registry.exactURLRecord(matching: url)?.deferredExternalResolution ?? deferred {
            registry[url].externalResolutionIntentCapture = .init(
                intent: res, sourceSnapshot: .init(source: ses.text, revision: ses.version),
                diskEventGeneration: currentExternalDiskEventGeneration(for: ses)
            )
            restartExternalResolutionIfNeeded(for: ses)
        } else if hadInspection { handleExternalChange(for: ses, advancingDiskEvent: false) }
        if ses.isDirty { scheduleAutosave(for: ses) }; return true
    }

    func recordWorkspaceTrashCleanupState(_ cleanupState: WorkspaceTrashStagingCleanupState) {
        guard case let .removalIndeterminate(loc) = cleanupState else { return }
        if !registry.workspaceTrashCleanupNotices.contains(where: { $0.stagingLocation == loc }) {
            let notice = WorkspaceTrashCleanupNotice(stagingLocation: loc)
            registry.workspaceTrashCleanupNotices.append(notice)
            KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
        }
        let dir = WorkspaceAnchoredItemTrasher.stagingDirectory(containing: loc) ?? loc
        present(MutErr.trashStagingCleanupRequired(dir.fileURL),
                title: "Trash Cleanup Needs Attention", for: shownSession)
    }
}
