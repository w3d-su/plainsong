import Foundation
import MarkdownCore

struct WorkspaceMutationTextRecoveryContext {
    let recoveryID: UUID, reason: TextRecord.Reason
    var originalURL: URL, fileKind: FileKind, persistedRevision: Int?
    var requiresExplicitStopTracking = false, sessionRevisionBaseline = 0, logicalRevisionBaseline = 0

    init(
        recoveryID: UUID, originalURL: URL, fileKind: FileKind, reason: TextRecord.Reason,
        persistedRevision: Int? = nil, requiresExplicitStopTracking: Bool = false,
        sessionRevisionBaseline: Int = 0, logicalRevisionBaseline: Int = 0
    ) {
        self.recoveryID = recoveryID; self.originalURL = originalURL; self.fileKind = fileKind; self.reason = reason
        self.persistedRevision = persistedRevision; self.requiresExplicitStopTracking = requiresExplicitStopTracking
        self.sessionRevisionBaseline = sessionRevisionBaseline; self.logicalRevisionBaseline = logicalRevisionBaseline
    }
}

@MainActor
extension AppState {
    func installWorkspaceMutationTextRecovery(for targets: [(DocumentSession, URL)], reason: TextRecord.Reason) {
        for (session, url) in targets {
            installWorkspaceMutationTextRecovery(
                for: session,
                originalURL: url,
                reason: reason
            )
        }
    }

    func installWorkspaceMutationTextRecovery(
        for session: DocumentSession,
        originalURL: URL,
        reason: TextRecord.Reason
    ) {
        guard registry[session].textRecoveryContext == nil else { return }
        let recoveryID = UUID()
        registry[session].textRecoveryContext = .init(
            recoveryID: recoveryID, originalURL: originalURL, fileKind: session.fileKind, reason: reason,
            persistedRevision: nil, sessionRevisionBaseline: session.version, logicalRevisionBaseline: session.version
        )
        registry.textRecoverySessions[recoveryID] = session
    }

    func scheduleWorkspaceMutationTextRecovery(for session: DocumentSession) {
        guard let ctx = registry[session].textRecoveryContext else { return }
        registry[session].textRecoveryTask?.cancel()
        if ctx.reason == .trash, registry.workspaceMutationNamespaceDepth > 0,
           presentError(
               title: "Could Not Preserve Recovery Copy",
               { try persistWorkspaceMutationTextRecovery(for: session) }
           )
        { return }
        registry[session].textRecoveryTask = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, let session, !Task.isCancelled else { return }
            registry[session].textRecoveryTask = nil
            presentError(title: "Could Not Preserve Recovery Copy") {
                try persistWorkspaceMutationTextRecovery(for: session)
            }
        }
    }

    func persistWorkspaceMutationTextRecovery(for session: DocumentSession) throws {
        guard var ctx = registry[session].textRecoveryContext else { return }
        guard !registry.textRecoveryLoadFailed else {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(ctx.originalURL)
        }
        let record = TextRecord(
            id: ctx.recoveryID, originalURL: ctx.originalURL, fileKind: ctx.fileKind, source: session.text,
            revision: workspaceMutationTextRecoveryLogicalRevision(for: session, context: ctx), reason: ctx.reason
        )
        do { try registry.textRecoveryStore.upsert(record) } catch {
            _ = try persistWorkspaceMutationTextRecoveryInOperationBundle(
                for: session,
                latestRecord: record
            ); throw error
        }
        ctx.persistedRevision = record.revision; registry[session].textRecoveryContext = ctx
    }

    func persistWorkspaceMutationTextRecovery(for sessions: [DocumentSession]) throws {
        var seen: Set<ObjectIdentifier> = []
        for session in sessions where seen.insert(ObjectIdentifier(session)).inserted {
            try persistWorkspaceMutationTextRecovery(for: session)
        }
    }

    @discardableResult
    func clearWorkspaceMutationTextRecovery(for session: DocumentSession) -> Bool {
        let id = ObjectIdentifier(session)
        guard var ctx = registry[id].textRecoveryContext else { return true }
        guard !ctx.requiresExplicitStopTracking else { refreshWorkspaceMutationReconciliationPrompt(); return false }
        do {
            try registry.textRecoveryStore.remove(id: ctx.recoveryID)
            registry.cancelTextRecoveryTask(for: id); registry[id].textRecoveryContext = nil
            registry.textRecoverySessions[ctx.recoveryID] = nil; return true
        } catch {
            ctx.requiresExplicitStopTracking = true; registry[id].textRecoveryContext = ctx
            do { try persistWorkspaceMutationTextRecovery(for: session); registry.cancelTextRecoveryTask(for: id)
            } catch {
                scheduleWorkspaceMutationTextRecovery(for: session)
            }
            refreshWorkspaceMutationReconciliationPrompt(); present(error, title: "Recovery Cleanup Needs Attention")
            return false
        }
    }

    func stopTrackingWorkspaceMutationTextRecovery(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard let ctx = registry[id].textRecoveryContext, ctx.requiresExplicitStopTracking else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        do {
            try persistWorkspaceMutationTextRecovery(for: session)
            try registry.textRecoveryStore.quarantine(id: ctx.recoveryID)
        } catch {
            present(error, title: "Could Not Stop Tracking Editor Recovery")
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        registry.cancelTextRecoveryTask(for: id); registry[id].textRecoveryContext = nil
        registry.textRecoverySessions[ctx.recoveryID] = nil
        if registry.workspaceMutationReconciliationPrompt?.recoveryID == ctx.recoveryID {
            registry.workspaceMutationReconciliationPrompt = nil
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func relocateWorkspaceMutationTextRecovery(for session: DocumentSession, to newURL: URL) {
        guard var ctx = registry[session].textRecoveryContext else { return }
        ctx.originalURL = newURL; ctx.fileKind = FileKind(url: newURL) ?? session.fileKind; ctx.persistedRevision = nil
        registry[session].textRecoveryContext = ctx
        presentError(title: "Could Not Preserve Recovery Copy") {
            try persistWorkspaceMutationTextRecovery(for: session)
        }
    }

    func finishWorkspaceMutationTextRecoveryAfterNotTrashed(_ records: [WorkspaceTrashSessionRecord]) {
        for record in records {
            let session = record.session
            if session.version != record.initialVersion || session.isDirty || hasPendingEditorSource(for: session) {
                presentError(title: "Could Not Preserve Recovery Copy") {
                    try persistWorkspaceMutationTextRecovery(for: session)
                }
            } else { _ = clearWorkspaceMutationTextRecovery(for: session) }
        }
    }

    func clearResolvedWorkspaceMutationTextRecovery(for sessions: [DocumentSession]) {
        var seen: Set<ObjectIdentifier> = []
        for session in sessions
            where seen.insert(ObjectIdentifier(session)).inserted && !session
            .isDirty && !hasPendingEditorSource(for: session)
        {
            _ = clearWorkspaceMutationTextRecovery(for: session)
        }
    }

    func restoreWorkspaceMutationTextRecoveryIfNeeded() {
        guard registry[shownSession].mutationRecoveryID == nil, registry[shownSession].textRecoveryContext == nil,
              let record = registry.pendingTextRecoveryRecords.first
        else { return }
        registry.pendingTextRecoveryRecords.removeFirst()
        let session = DocumentSession(
            text: record.source,
            url: record.originalURL,
            fileKind: record.fileKind,
            isDirty: true
        )
        registry[session].textRecoveryContext = .init(
            recoveryID: record.id, originalURL: record.originalURL, fileKind: record.fileKind, reason: record.reason,
            persistedRevision: record.revision, sessionRevisionBaseline: session.version,
            logicalRevisionBaseline: record.revision
        )
        registry.textRecoverySessions[record.id] = session
        registry[session].unanchoredOwnershipProof = .unavailable(fileURL: record.originalURL)
        registry.setDetached(true, for: record.originalURL)
        setCurrentDocument(session, synchronizingWorkspaceTree: false)
        handleSessionEvictions(registry.sessionPolicy.access(
            record.originalURL, isDirty: true, protectedURLs: protectedSessionURLs(),
            installedURLs: installedSessionURLs()
        ))
        restoreRecoveryPrompt(for: session)
    }

    func prepareForTermination() -> Bool {
        do { try validateWorkspaceMutationRecoveryStoresLoaded() } catch {
            presentOnHome(error, title: "Could Not Quit"); return false
        }
        let sessions = workspaceMutationTerminationSessions()
        if let pending = sessions.first(where: { hasPendingEditorSource(for: $0) }) {
            let url = sessionStateURL(for: pending) ?? pending.fileURL ?? URL(fileURLWithPath: "/")
            present(
                AppStateError.pendingEditorSource(url),
                title: "Could Not Quit",
                for: pending,
                activatesWindow: true
            )
            return false
        }
        guard imageAssetInsertionAllowsTermination(), persistTerminationTextRecoveries(for: sessions),
              terminationNamespaceIsIdle()
        else { return false }
        return verifyTerminationSessionsSaved(sessions, failedAutosaves: flushAutosaveIfNeeded())
    }

    private func persistTerminationTextRecoveries(for sessions: [DocumentSession]) -> Bool {
        do {
            for session in sessions where registry[session].textRecoveryContext != nil {
                if session.isDirty { try persistWorkspaceMutationTextRecovery(for: session) } else if
                    registry.workspaceMutationNamespaceDepth == 0, registry[session].mutationRecoveryID == nil,
                    !clearWorkspaceMutationTextRecovery(for: session)
                { return false }
            }
            return true
        } catch { presentOnHome(error, title: "Could Not Preserve Recovery Copy"); return false }
    }

    private func terminationNamespaceIsIdle() -> Bool {
        if registry.workspaceMutationNamespaceDepth != 0 {
            let url = workspaceRootURL ?? sessionStateURL(for: shownSession) ?? shownSession
                .fileURL ?? URL(fileURLWithPath: "/")
            presentOnHome(AppStateError.workspaceMutationInProgress(url), title: "Could Not Quit"); return false
        }
        if let first = registry.mutationRecoveries.values.first {
            presentOnHome(MutErr.indeterminateSession(first.sourceURL), title: "Could Not Quit"); return false
        }
        return true
    }

    private func verifyTerminationSessionsSaved(_ sessions: [DocumentSession],
                                                failedAutosaves: Set<ObjectIdentifier>) -> Bool
    {
        for session in sessions {
            if session.isDirty {
                guard let ctx = registry[session].textRecoveryContext,
                      ctx.persistedRevision == workspaceMutationTextRecoveryLogicalRevision(for: session, context: ctx)
                else {
                    if failedAutosaves.contains(ObjectIdentifier(session)) {
                        if let win = registry.connectedWindows.first(where: { $0.shownSession === session }) {
                            KeyWindowRouter.shared.focus(win)
                        }
                    } else { presentUnsavedChangesPreventTermination(for: session) }
                    return false
                }
            } else if registry[session].textRecoveryContext != nil, !clearWorkspaceMutationTextRecovery(for: session) {
                presentUnsavedChangesPreventTermination(for: session); return false
            }
        }
        return true
    }

    func workspaceMutationTerminationSessions() -> [DocumentSession] {
        registry.sessions(from: RegistrySessionSource.allManaged + [.textRecovery, .fileBackedWindowDocuments])
    }

    func workspaceMutationTextRecoveryLogicalRevision(
        for session: DocumentSession, context: WorkspaceMutationTextRecoveryContext
    ) -> Int {
        context.logicalRevisionBaseline + max(0, session.version - context.sessionRevisionBaseline)
    }

    func isActionableWorkspaceMutationTextRecoverySession(_ session: DocumentSession) -> Bool {
        let rec = registry[session]
        guard let ctx = rec.textRecoveryContext, let stateURL = sessionStateURL(for: session) else { return false }
        if ctx.requiresExplicitStopTracking || registry.exactURLRecord(matching: stateURL)?
            .isDetached == true { return true }
        if case .some(.unavailable) = rec.unanchoredOwnershipProof { return true }
        return false
    }

    private func presentUnsavedChangesPreventTermination(for session: DocumentSession) {
        let url = sessionStateURL(for: session) ?? session.fileURL ?? URL(fileURLWithPath: "/")
        present(
            AppStateError.unsavedChangesPreventTermination(url),
            title: "Could Not Quit",
            for: session,
            activatesWindow: true
        )
    }

    private func imageAssetInsertionAllowsTermination() -> Bool {
        guard let insertion = registry.activeImageInsertions.values.first else { return true }
        let error = AppStateError.workspaceMutationInProgress(insertion.rootURL)
        if let busy = KeyWindowRouter.shared.facades(in: registry)
            .first(where: { $0.windowState === insertion.window.window })
        {
            busy.present(error, title: "Could Not Quit"); KeyWindowRouter.shared.focus(busy.windowState)
        } else { presentOnHome(error, title: "Could Not Quit") }
        return false
    }
}
