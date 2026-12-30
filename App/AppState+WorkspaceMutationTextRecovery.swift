import Foundation
import MarkdownCore

struct WorkspaceMutationTextRecoveryContext {
    let recoveryID: UUID; var originalURL: URL, fileKind: FileKind; let reason: TextRecord.Reason
    var persistedRevision: Int?; var requiresExplicitStopTracking = false
    var sessionRevisionBaseline = 0, logicalRevisionBaseline = 0
}

@MainActor extension AppState {
    func installWorkspaceMutationTextRecovery(for targets: [(DocumentSession, URL)], reason: TextRecord.Reason) {
        targets.forEach { installWorkspaceMutationTextRecovery(for: $0.0, originalURL: $0.1, reason: reason) }
    }

    func installWorkspaceMutationTextRecovery(
        for session: DocumentSession, originalURL: URL, reason: TextRecord.Reason
    ) {
        guard registry[session].textRecoveryContext == nil else { return }
        let recoveryID = UUID()
        registry[session].textRecoveryContext = .init(
            recoveryID: recoveryID, originalURL: originalURL, fileKind: session.fileKind, reason: reason,
            persistedRevision: nil, sessionRevisionBaseline: session.version, logicalRevisionBaseline: session.version
        )
        registry.workspaceMutationTextRecoverySessions[recoveryID] = session
    }

    func scheduleWorkspaceMutationTextRecovery(for session: DocumentSession) {
        guard let ctx = registry[session].textRecoveryContext else { return }
        registry[session].textRecoveryTask?.cancel()
        if ctx.reason == .trash, registry.workspaceMutationNamespaceDepth > 0,
           presentError(title: "Could Not Preserve Recovery Copy", {
               try persistWorkspaceMutationTextRecovery(for: session)
           }) { return }
        registry[session].textRecoveryTask = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, let session, !Task.isCancelled else { return }; registry[session].textRecoveryTask = nil
            presentError(title: "Could Not Preserve Recovery Copy") {
                try persistWorkspaceMutationTextRecovery(for: session)
            }
        }
    }

    func persistWorkspaceMutationTextRecovery(for session: DocumentSession) throws {
        guard var ctx = registry[session].textRecoveryContext else { return }
        guard !registry.workspaceMutationTextRecoveryLoadFailed else {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(ctx.originalURL)
        }
        let record = TextRecord(
            id: ctx.recoveryID, originalURL: ctx.originalURL, fileKind: ctx.fileKind, source: session.text,
            revision: workspaceMutationTextRecoveryLogicalRevision(for: session, context: ctx), reason: ctx.reason
        )
        do { try registry.workspaceMutationTextRecoveryStore.upsert(record) } catch {
            _ = try persistWorkspaceMutationTextRecoveryInOperationBundle(for: session, latestRecord: record)
            throw error
        }
        ctx.persistedRevision = record.revision; registry[session].textRecoveryContext = ctx
    }

    func persistWorkspaceMutationTextRecovery(for sessions: [DocumentSession]) throws {
        var seen: Set<ObjectIdentifier> = []
        for ses in sessions where seen.insert(ObjectIdentifier(ses)).inserted {
            try persistWorkspaceMutationTextRecovery(for: ses)
        }
    }

    @discardableResult func clearWorkspaceMutationTextRecovery(for session: DocumentSession) -> Bool {
        let id = ObjectIdentifier(session), reg = registry
        guard var ctx = reg[id].textRecoveryContext else { return true }
        guard !ctx.requiresExplicitStopTracking else { refreshWorkspaceMutationReconciliationPrompt(); return false }
        do {
            try reg.workspaceMutationTextRecoveryStore.remove(id: ctx.recoveryID)
            reg.cancelTextRecoveryTask(for: id); reg[id].textRecoveryContext = nil
            reg.workspaceMutationTextRecoverySessions[ctx.recoveryID] = nil; return true
        } catch {
            ctx.requiresExplicitStopTracking = true; reg[id].textRecoveryContext = ctx
            do {
                try persistWorkspaceMutationTextRecovery(for: session); reg.cancelTextRecoveryTask(for: id)
            } catch { scheduleWorkspaceMutationTextRecovery(for: session) }
            refreshWorkspaceMutationReconciliationPrompt(); present(error, title: "Recovery Cleanup Needs Attention")
            return false
        }
    }

    func stopTrackingWorkspaceMutationTextRecovery(for session: DocumentSession) {
        let id = ObjectIdentifier(session), reg = registry
        guard let ctx = reg[id].textRecoveryContext, ctx.requiresExplicitStopTracking else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        do {
            try persistWorkspaceMutationTextRecovery(for: session)
            try reg.workspaceMutationTextRecoveryStore.quarantine(id: ctx.recoveryID)
        } catch {
            present(error, title: "Could Not Stop Tracking Editor Recovery")
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        reg.cancelTextRecoveryTask(for: id); reg[id].textRecoveryContext = nil
        reg.workspaceMutationTextRecoverySessions[ctx.recoveryID] = nil
        if reg.workspaceMutationReconciliationPrompt?.recoveryID == ctx.recoveryID {
            reg.workspaceMutationReconciliationPrompt = nil
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func finishWorkspaceMutationTextRecoveryAfterNotTrashed(_ records: [WorkspaceTrashSessionRecord]) {
        for rec in records {
            let ses = rec.session
            if ses.version != rec.initialVersion || ses.isDirty || hasPendingEditorSource(for: ses) {
                presentError(title: "Could Not Preserve Recovery Copy") {
                    try persistWorkspaceMutationTextRecovery(for: ses)
                }
            } else { _ = clearWorkspaceMutationTextRecovery(for: ses) }
        }
    }

    func clearResolvedWorkspaceMutationTextRecovery(for sessions: [DocumentSession]) {
        var seen: Set<ObjectIdentifier> = []
        for ses in sessions
            where seen.insert(ObjectIdentifier(ses)).inserted && !ses.isDirty && !hasPendingEditorSource(for: ses)
        {
            _ = clearWorkspaceMutationTextRecovery(for: ses)
        }
    }

    func restoreWorkspaceMutationTextRecoveryIfNeeded() {
        let reg = registry
        guard reg[shownSession].mutationRecoveryID == nil, reg[shownSession].textRecoveryContext == nil,
              let rec = reg.pendingWorkspaceMutationTextRecoveryRecords.first else { return }
        reg.pendingWorkspaceMutationTextRecoveryRecords.removeFirst()
        let ses = DocumentSession(text: rec.source, url: rec.originalURL, fileKind: rec.fileKind, isDirty: true)
        reg[ses].textRecoveryContext = .init(
            recoveryID: rec.id, originalURL: rec.originalURL, fileKind: rec.fileKind, reason: rec.reason,
            persistedRevision: rec.revision, sessionRevisionBaseline: ses.version, logicalRevisionBaseline: rec.revision
        )
        reg.workspaceMutationTextRecoverySessions[rec.id] = ses
        reg[ses].unanchoredOwnershipProof = .unavailable(fileURL: rec.originalURL)
        reg.setDetached(true, for: rec.originalURL); setCurrentDocument(ses, synchronizingWorkspaceTree: false)
        handleSessionAccess(url: rec.originalURL, isDirty: true); restoreRecoveryPrompt(for: ses)
    }

    func prepareForTermination() -> Bool {
        let reg = registry
        do { try validateWorkspaceMutationRecoveryStoresLoaded() } catch {
            presentOnHome(error, title: "Could Not Quit"); return false
        }
        let sessions = workspaceMutationTerminationSessions()
        if let pending = sessions.first(where: { hasPendingEditorSource(for: $0) }) {
            let url = sessionStateURL(for: pending) ?? pending.fileURL ?? URL(fileURLWithPath: "/")
            present(AppStateError.pendingEditorSource(url), title: "Could Not Quit",
                    for: pending, activatesWindow: true)
            return false
        }
        if let ins = reg.activeImageInsertions.values.first {
            let err = AppStateError.workspaceMutationInProgress(ins.rootURL)
            if let busy = KeyWindowRouter.shared.facades(in: reg)
                .first(where: { $0.windowState === ins.window.window })
            {
                busy.present(err, title: "Could Not Quit"); KeyWindowRouter.shared.focus(busy.windowState)
            } else { presentOnHome(err, title: "Could Not Quit") }
            return false
        }
        do {
            for ses in sessions where reg[ses].textRecoveryContext != nil {
                if ses.isDirty {
                    try persistWorkspaceMutationTextRecovery(for: ses)
                } else if reg.workspaceMutationNamespaceDepth == 0, reg[ses].mutationRecoveryID == nil,
                          !clearWorkspaceMutationTextRecovery(for: ses) { return false }
            }
        } catch { presentOnHome(error, title: "Could Not Preserve Recovery Copy"); return false }
        if reg.workspaceMutationNamespaceDepth != 0 {
            let url = workspaceRootURL ?? sessionStateURL(for: shownSession)
                ?? shownSession.fileURL ?? URL(fileURLWithPath: "/")
            presentOnHome(AppStateError.workspaceMutationInProgress(url), title: "Could Not Quit"); return false
        }
        if let first = reg.workspaceMutationRecoveries.values.first {
            presentOnHome(MutErr.indeterminateSession(first.sourceURL), title: "Could Not Quit"); return false
        }
        return verifyTerminationSessionsSaved(sessions, failedAutosaves: flushAutosaveIfNeeded())
    }

    private func verifyTerminationSessionsSaved(
        _ sessions: [DocumentSession], failedAutosaves: Set<ObjectIdentifier>
    ) -> Bool {
        let block: (DocumentSession) -> Void = { ses in
            let url = self.sessionStateURL(for: ses) ?? ses.fileURL ?? URL(fileURLWithPath: "/")
            self.present(AppStateError.unsavedChangesPreventTermination(url), title: "Could Not Quit",
                         for: ses, activatesWindow: true)
        }
        for ses in sessions {
            if ses.isDirty {
                guard let ctx = registry[ses].textRecoveryContext,
                      ctx.persistedRevision == workspaceMutationTextRecoveryLogicalRevision(for: ses, context: ctx)
                else {
                    if failedAutosaves.contains(ObjectIdentifier(ses)) {
                        if let win = registry.connectedWindows.first(where: { $0.shownSession === ses }) {
                            KeyWindowRouter.shared.focus(win)
                        }
                    } else { block(ses) }
                    return false
                }
            } else if registry[ses].textRecoveryContext != nil, !clearWorkspaceMutationTextRecovery(for: ses) {
                block(ses); return false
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
        guard let ctx = rec.textRecoveryContext, let url = sessionStateURL(for: session) else { return false }
        if ctx.requiresExplicitStopTracking || registry.exactURLRecord(matching: url)?.isDetached == true {
            return true
        }
        if case .some(.unavailable) = rec.unanchoredOwnershipProof { return true }; return false
    }
}
