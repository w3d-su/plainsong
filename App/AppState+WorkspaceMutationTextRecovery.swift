import Foundation
import MarkdownCore

struct WorkspaceMutationTextRecoveryContext {
    let recoveryID: UUID
    var originalURL: URL
    var fileKind: FileKind
    let reason: WorkspaceMutationTextRecoveryRecord.Reason
    var persistedRevision: Int?
    var requiresExplicitStopTracking = false
    let sessionRevisionBaseline: Int
    let logicalRevisionBaseline: Int

    init(
        recoveryID: UUID,
        originalURL: URL,
        fileKind: FileKind,
        reason: WorkspaceMutationTextRecoveryRecord.Reason,
        persistedRevision: Int?,
        sessionRevisionBaseline: Int = 0,
        logicalRevisionBaseline: Int = 0
    ) {
        self.recoveryID = recoveryID
        self.originalURL = originalURL
        self.fileKind = fileKind
        self.reason = reason
        self.persistedRevision = persistedRevision
        self.sessionRevisionBaseline = sessionRevisionBaseline
        self.logicalRevisionBaseline = logicalRevisionBaseline
    }
}

@MainActor
extension AppState {
    func installWorkspaceMutationTextRecovery(
        for records: [WorkspaceTrashSessionRecord],
        reason: WorkspaceMutationTextRecoveryRecord.Reason
    ) {
        for record in records {
            installWorkspaceMutationTextRecovery(
                for: record.session,
                originalURL: record.oldURL,
                reason: reason
            )
        }
    }

    func installWorkspaceMutationTextRecovery(
        for records: [WorkspaceSessionRelocationRecord],
        reason: WorkspaceMutationTextRecoveryRecord.Reason
    ) {
        for record in records {
            installWorkspaceMutationTextRecovery(
                for: record.session,
                originalURL: record.oldURL,
                reason: reason
            )
        }
    }

    func installWorkspaceMutationTextRecovery(
        for session: DocumentSession,
        originalURL: URL,
        reason: WorkspaceMutationTextRecoveryRecord.Reason
    ) {
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].textRecoveryContext == nil else { return }
        let recoveryID = UUID()
        registry.table[session: id].textRecoveryContext = WorkspaceMutationTextRecoveryContext(
            recoveryID: recoveryID, originalURL: originalURL, fileKind: session.fileKind,
            reason: reason, persistedRevision: nil,
            sessionRevisionBaseline: session.version, logicalRevisionBaseline: session.version
        )
        registry.workspaceMutationTextRecoverySessions[recoveryID] = session
    }

    func scheduleWorkspaceMutationTextRecovery(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard let context = registry.table[session: id].textRecoveryContext else { return }
        registry.table[session: id].textRecoveryTask?.cancel()
        if context.reason == .trash, registry.workspaceMutationNamespaceDepth > 0 {
            do { try persistWorkspaceMutationTextRecovery(for: session) } catch { present(
                error,
                title: "Could Not Preserve Recovery Copy"
            ); scheduleTextRecoveryRetry(for: session) }
            return
        }
        scheduleTextRecoveryRetry(for: session)
    }

    func persistWorkspaceMutationTextRecovery(for session: DocumentSession) throws {
        let id = ObjectIdentifier(session)
        guard var context = registry.table[session: id].textRecoveryContext else { return }
        guard !registry.workspaceMutationTextRecoveryLoadFailed else {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(context.originalURL)
        }
        let record = WorkspaceMutationTextRecoveryRecord(
            id: context.recoveryID, originalURL: context.originalURL, fileKind: context.fileKind,
            source: session.text,
            revision: workspaceMutationTextRecoveryLogicalRevision(for: session, context: context),
            reason: context.reason
        )
        do {
            try registry.workspaceMutationTextRecoveryStore.upsert(record)
        } catch {
            let standaloneError = error
            let backedUp = try persistWorkspaceMutationTextRecoveryInOperationBundle(for: session, latestRecord: record)
            guard backedUp else { throw standaloneError }
            throw standaloneError
        }
        context.persistedRevision = record.revision
        registry.table[session: id].textRecoveryContext = context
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
        guard var context = registry.table[session: id].textRecoveryContext else { return true }
        guard !context.requiresExplicitStopTracking else {
            refreshWorkspaceMutationReconciliationPrompt()
            return false
        }
        do {
            try registry.workspaceMutationTextRecoveryStore.remove(id: context.recoveryID)
            registry.cancelTextRecoveryTask(for: id)
            registry.table[session: id].textRecoveryContext = nil
            registry.workspaceMutationTextRecoverySessions[context.recoveryID] = nil
            return true
        } catch {
            context.requiresExplicitStopTracking = true
            registry.table[session: id].textRecoveryContext = context
            do {
                try persistWorkspaceMutationTextRecovery(for: session)
                registry.cancelTextRecoveryTask(for: id)
            } catch {
                scheduleWorkspaceMutationTextRecovery(for: session)
            }
            refreshWorkspaceMutationReconciliationPrompt()
            present(error, title: "Recovery Cleanup Needs Attention")
            return false
        }
    }

    func stopTrackingWorkspaceMutationTextRecovery(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard let context = registry.table[session: id].textRecoveryContext, context.requiresExplicitStopTracking else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        do {
            try persistWorkspaceMutationTextRecovery(for: session)
            try registry.workspaceMutationTextRecoveryStore.quarantine(id: context.recoveryID)
        } catch {
            present(error, title: "Could Not Stop Tracking Editor Recovery")
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        registry.cancelTextRecoveryTask(for: id)
        registry.table[session: id].textRecoveryContext = nil
        registry.workspaceMutationTextRecoverySessions[context.recoveryID] = nil
        if registry.workspaceMutationReconciliationPrompt?.recoveryID == context.recoveryID {
            registry.workspaceMutationReconciliationPrompt = nil
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func relocateWorkspaceMutationTextRecovery(for session: DocumentSession, to newURL: URL) {
        let id = ObjectIdentifier(session)
        guard var context = registry.table[session: id].textRecoveryContext else { return }
        context.originalURL = newURL
        context.fileKind = FileKind(url: newURL) ?? session.fileKind
        context.persistedRevision = nil
        registry.table[session: id].textRecoveryContext = context
        do { try persistWorkspaceMutationTextRecovery(for: session) } catch { present(
            error,
            title: "Could Not Preserve Recovery Copy"
        ) }
    }

    func finishWorkspaceMutationTextRecoveryAfterNotTrashed(_ records: [WorkspaceTrashSessionRecord]) {
        for record in records {
            let session = record.session
            if session.version != record.initialVersion || session.isDirty || hasPendingEditorSource(for: session) {
                do { try persistWorkspaceMutationTextRecovery(for: session) } catch { present(
                    error,
                    title: "Could Not Preserve Recovery Copy"
                ) }
            } else {
                _ = clearWorkspaceMutationTextRecovery(for: session)
            }
        }
    }

    func clearResolvedWorkspaceMutationTextRecovery(for sessions: [DocumentSession]) {
        var seen: Set<ObjectIdentifier> = []
        for session in sessions where seen.insert(ObjectIdentifier(session)).inserted {
            if !session.isDirty, !hasPendingEditorSource(for: session) {
                _ = clearWorkspaceMutationTextRecovery(for: session)
            }
        }
    }

    func restoreWorkspaceMutationTextRecoveryIfNeeded() {
        let currentID = ObjectIdentifier(shownSession)
        guard registry.table[session: currentID].mutationRecoveryID == nil,
              registry.table[session: currentID].textRecoveryContext == nil,
              let record = registry.pendingWorkspaceMutationTextRecoveryRecords.first
        else { return }
        registry.pendingWorkspaceMutationTextRecoveryRecords.removeFirst()
        let session = DocumentSession(
            text: record.source,
            url: record.originalURL,
            fileKind: record.fileKind,
            isDirty: true
        )
        let id = ObjectIdentifier(session)
        registry.table[session: id].textRecoveryContext = WorkspaceMutationTextRecoveryContext(
            recoveryID: record.id, originalURL: record.originalURL, fileKind: record.fileKind,
            reason: record.reason, persistedRevision: record.revision,
            sessionRevisionBaseline: session.version, logicalRevisionBaseline: record.revision
        )
        registry.workspaceMutationTextRecoverySessions[record.id] = session
        registry.table[session: id].unanchoredOwnershipProof = .unavailable(fileURL: record.originalURL)
        registry.setDetached(true, for: record.originalURL)
        setCurrentDocument(session, synchronizingWorkspaceTree: false)
        handleSessionEvictions(registry.sessionPolicy.access(
            record.originalURL, isDirty: true,
            protectedURLs: protectedSessionURLs(), installedURLs: installedSessionURLs()
        ))
        restoreRecoveryPrompt(for: session)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func prepareForTermination() -> Bool {
        do { try validateWorkspaceMutationRecoveryStoresLoaded() } catch { presentOnHome(
            error,
            title: "Could Not Quit"
        ); return false }
        let sessions = workspaceMutationTerminationSessions()
        if let pending = sessions.first(where: { hasPendingEditorSource(for: $0) }) {
            present(
                AppStateError
                    .pendingEditorSource(sessionStateURL(for: pending) ?? pending.fileURL ?? URL(fileURLWithPath: "/")),
                title: "Could Not Quit", for: pending, activatesWindow: true
            )
            return false
        }
        guard imageAssetInsertionAllowsTermination() else { return false }
        do {
            for session in sessions {
                let id = ObjectIdentifier(session)
                guard registry.table[session: id].textRecoveryContext != nil else { continue }
                if session.isDirty {
                    try persistWorkspaceMutationTextRecovery(for: session)
                } else if registry.workspaceMutationNamespaceDepth == 0,
                          registry.table[session: id].mutationRecoveryID == nil,
                          !clearWorkspaceMutationTextRecovery(for: session)
                { return false }
            }
        } catch {
            presentOnHome(error, title: "Could Not Preserve Recovery Copy")
            return false
        }
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            presentOnHome(
                AppStateError.workspaceMutationInProgress(
                    workspaceRootURL ?? sessionStateURL(for: shownSession) ?? shownSession
                        .fileURL ?? URL(fileURLWithPath: "/")
                ),
                title: "Could Not Quit"
            )
            return false
        }
        guard registry.workspaceMutationRecoveries.isEmpty else {
            presentOnHome(
                WorkspaceMutationError.indeterminateSession(
                    registry.workspaceMutationRecoveries.values.first?.sourceURL ?? URL(fileURLWithPath: "/")
                ),
                title: "Could Not Quit"
            )
            return false
        }
        let failedAutosaves = flushAutosaveIfNeeded()
        for session in sessions {
            let id = ObjectIdentifier(session)
            if session.isDirty {
                guard let context = registry.table[session: id].textRecoveryContext,
                      context.persistedRevision == workspaceMutationTextRecoveryLogicalRevision(
                          for: session,
                          context: context
                      )
                else {
                    if failedAutosaves.contains(id) {
                        if let window = registry.connectedWindows.first(where: { $0.shownSession === session }) {
                            KeyWindowRouter.shared.focus(window)
                        }
                    } else {
                        presentUnsavedChangesPreventTermination(for: session)
                    }
                    return false
                }
            } else if registry.table[session: id].textRecoveryContext != nil,
                      !clearWorkspaceMutationTextRecovery(for: session)
            {
                presentUnsavedChangesPreventTermination(for: session)
                return false
            }
        }
        return true
    }

    func workspaceMutationTerminationSessions() -> [DocumentSession] {
        var seen: Set<ObjectIdentifier> = []
        return (workspaceMutationManagedSessions()
            + registry.sessions(from: [.textRecovery, .fileBackedWindowDocuments]))
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    func workspaceMutationTextRecoveryLogicalRevision(
        for session: DocumentSession,
        context: WorkspaceMutationTextRecoveryContext
    ) -> Int {
        context.logicalRevisionBaseline + max(0, session.version - context.sessionRevisionBaseline)
    }

    func isActionableWorkspaceMutationTextRecoverySession(_ session: DocumentSession) -> Bool {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        guard let context = record.textRecoveryContext, let stateURL = sessionStateURL(for: session) else {
            return false
        }
        if context.requiresExplicitStopTracking { return true }
        if registry.exactURLRecord(matching: stateURL, matcher: exactFileURLSpellingMatches)?.isDetached == true {
            return true
        }
        if case .some(.unavailable) = record.unanchoredOwnershipProof { return true }
        return false
    }

    private func scheduleTextRecoveryRetry(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        registry.table[session: id].textRecoveryTask = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, let session, !Task.isCancelled else { return }
            registry.table[session: id].textRecoveryTask = nil
            do { try persistWorkspaceMutationTextRecovery(for: session) } catch { present(
                error,
                title: "Could Not Preserve Recovery Copy"
            ) }
        }
    }

    private func presentUnsavedChangesPreventTermination(for session: DocumentSession) {
        present(
            AppStateError.unsavedChangesPreventTermination(
                sessionStateURL(for: session) ?? session.fileURL ?? URL(fileURLWithPath: "/")
            ),
            title: "Could Not Quit", for: session, activatesWindow: true
        )
    }

    private func imageAssetInsertionAllowsTermination() -> Bool {
        guard let insertion = registry.activeImageInsertions.values.first else { return true }
        let error = AppStateError.workspaceMutationInProgress(insertion.rootURL)
        if let busy = KeyWindowRouter.shared.facades(in: registry).first(where: {
            $0.windowState === insertion.window.window
        }) {
            busy.present(error, title: "Could Not Quit")
            KeyWindowRouter.shared.focus(busy.windowState)
            return false
        }
        presentOnHome(error, title: "Could Not Quit")
        return false
    }
}
