import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func restoreWorkspaceMutationOperationRecoveryIfNeeded() {
        guard !pendingWorkspaceMutationOperationRecoveryRecords.isEmpty else { return }
        let records = pendingWorkspaceMutationOperationRecoveryRecords
        pendingWorkspaceMutationOperationRecoveryRecords.removeAll()
        mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(from: records)

        for record in records {
            workspaceMutationOperationRecoveryRecords[record.id] = record
            do {
                workspaceMutationRecoveries[record.id] = try restoreWorkspaceMutationOperationRecovery(record)
            } catch let error as WorkspaceMutationOperationRecoveryError {
                workspaceMutationRecoveries[record.id] = .unavailable(.init(record: record, failure: error))
            } catch {
                workspaceMutationRecoveries[record.id] = .unavailable(.init(
                    record: record, failure: .rootBookmarkUnavailable(record.sourceURL)
                ))
            }
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func restoreWorkspaceMutationOperationRecovery(
        _ installedRecord: WorkspaceMutationOperationRecoveryRecord
    ) throws -> WorkspaceMutationRecoveryContext {
        var isStale = false
        let rootURL: URL
        do {
            rootURL = try URL(
                resolvingBookmarkData: installedRecord.rootBookmarkData,
                options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale
            )
        } catch {
            throw WorkspaceMutationOperationRecoveryError.rootBookmarkUnavailable(installedRecord.sourceURL)
        }
        let authority: WorkspaceFileSystemRootAuthority
        do {
            authority = try WorkspaceFileSystemRootAuthority(rootURL: rootURL, securityScopedURL: rootURL)
        } catch {
            throw WorkspaceMutationOperationRecoveryError.rootBookmarkUnavailable(installedRecord.sourceURL)
        }
        guard authority.directoryMutationExpectation == installedRecord.rootExpectation.runtimeValue else {
            throw WorkspaceMutationOperationRecoveryError.rootAuthorityChanged(installedRecord.sourceURL)
        }

        var record = installedRecord
        var shouldPersist = false
        if isStale {
            let refreshed = try SecurityScopedAccess.withAccess(to: rootURL) {
                try rootURL.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            }
            record = record.replacingRootBookmark(refreshed, rootDisplayURL: authority.canonicalRootURL)
            shouldPersist = true
        }
        let restored = restoreRecordBookmarkLocators(record)
        record = restored.record
        if shouldPersist || restored.didUpdate {
            try workspaceMutationOperationRecoveryStore.upsert(record)
        }
        workspaceMutationOperationRecoveryRecords[record.id] = record
        return try workspaceMutationRecoveryContext(
            from: record, rootAuthority: authority, restoredAuthorities: restored.authorities
        )
    }

    func persistAndInstallWorkspaceMutationRecovery(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try persistWorkspaceMutationRecoveryIntent(recovery)
        workspaceMutationRecoveries[recovery.id] = recovery
    }

    func persistWorkspaceMutationRecoveryIntent(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try validateWorkspaceMutationOperationRecoveryStoreLoaded(at: recovery.sourceURL)
        let record = try workspaceMutationOperationRecoveryRecord(for: recovery)
        workspaceMutationOperationRecoveryRecords[recovery.id] = record
        try workspaceMutationOperationRecoveryStore.upsert(record)
    }

    func persistWorkspaceMutationRecoveryUpdate(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try persistAndInstallWorkspaceMutationRecovery(recovery)
    }

    func removePersistedWorkspaceMutationRecovery(id: UUID) throws {
        try validateWorkspaceMutationOperationRecoveryStoreLoaded(
            at: workspaceMutationOperationRecoveryRecords[id]?.sourceURL
        )
        if workspaceMutationTextRecoveryLoadFailed,
           let record = workspaceMutationOperationRecoveryRecords[id],
           !record.textRecoveryRecords.isEmpty
        {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(record.sourceURL)
        }
        if workspaceMutationOperationRecoveryIDsWithUnpromotedText.contains(id),
           let record = workspaceMutationOperationRecoveryRecords[id]
        {
            try promoteBundledWorkspaceMutationTextRecoveryRecords(record)
            workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(id)
        }
        do {
            try workspaceMutationOperationRecoveryStore.remove(id: id)
        } catch {
            if let record = workspaceMutationOperationRecoveryRecords[id] {
                try? workspaceMutationOperationRecoveryStore.upsert(record)
            }
            throw error
        }
        workspaceMutationOperationRecoveryRecords[id] = nil
    }

    func ensureWorkspaceMutationRecoveryTextIsDurable(_ recovery: WorkspaceMutationRecoveryContext) throws {
        for session in recovery.remainingSessions {
            let id = ObjectIdentifier(session)
            guard let context = workspaceMutationTextRecoveryContexts[id] else { continue }
            if context.persistedRevision != workspaceMutationTextRecoveryLogicalRevision(for: session, context: context) {
                try persistWorkspaceMutationTextRecovery(for: session)
            }
        }
    }

    func markWorkspaceMutationRecoveryBundledTextCommitted(id: UUID) {
        workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(id)
    }

    /// Shared journal helper: persists text recovery for remaining sessions; on failure,
    /// re-persists the operation journal as bundled fallback and marks text unpromoted.
    func ensureMutationRecoveryTextDurableOrFallback(
        _ recovery: WorkspaceMutationRecoveryContext,
        onFallback: () -> Void,
        indeterminateURL: URL,
        indeterminateFailure: WorkspaceItemMutationFailure
    ) throws {
        do {
            try ensureWorkspaceMutationRecoveryTextIsDurable(recovery)
        } catch {
            do { try persistWorkspaceMutationRecoveryIntent(recovery) }
            catch { present(error, title: "Could Not Preserve Workspace Recovery") }
            workspaceMutationOperationRecoveryIDsWithUnpromotedText.insert(recovery.id)
            onFallback()
            throw WorkspaceMutationError.indeterminateOperation(indeterminateURL, indeterminateFailure)
        }
    }

    /// Shared journal finalizer: marks bundled text committed, removes persisted recovery,
    /// clears runtime recovery, or installs cleanup recovery on remove failure.
    func finalizeAndRemoveMutationRecovery(
        id: UUID,
        verifiedRecovery: WorkspaceMutationRecoveryContext,
        onCleanupFailure: () -> Void,
        indeterminateURL: URL,
        indeterminateFailure: WorkspaceItemMutationFailure
    ) throws {
        markWorkspaceMutationRecoveryBundledTextCommitted(id: id)
        do {
            try removePersistedWorkspaceMutationRecovery(id: id)
            clearInstalledWorkspaceMutationRecovery(id: id, knownRecovery: verifiedRecovery)
        } catch {
            onCleanupFailure()
            throw WorkspaceMutationError.indeterminateOperation(indeterminateURL, indeterminateFailure)
        }
    }

    @discardableResult
    func persistWorkspaceMutationTextRecoveryInOperationBundle(
        for session: DocumentSession,
        latestRecord: WorkspaceMutationTextRecoveryRecord? = nil
    ) throws -> Bool {
        try validateWorkspaceMutationOperationRecoveryStoreLoaded(
            at: sessionStateURL(for: session) ?? session.fileURL
        )
        let id = ObjectIdentifier(session)
        guard let context = workspaceMutationTextRecoveryContexts[id],
              let latest = latestRecord ?? workspaceMutationTextRecoveryRecord(for: session),
              let entry = workspaceMutationOperationRecoveryRecords
                  .sorted(by: { $0.key.uuidString < $1.key.uuidString })
                  .first(where: { $0.value.textRecoveryRecords.contains { $0.id == context.recoveryID } })
        else { return false }
        var bundled = entry.value.textRecoveryRecords
        if let index = bundled.firstIndex(where: { $0.id == context.recoveryID }),
           workspaceMutationTextRecoveryRecord(latest, isNewerThan: bundled[index])
        {
            bundled[index] = latest
            let updated = entry.value.replacingPayload(entry.value.payload, textRecoveryRecords: bundled)
            try workspaceMutationOperationRecoveryStore.upsert(updated)
            workspaceMutationOperationRecoveryRecords[entry.key] = updated
        }
        workspaceMutationOperationRecoveryIDsWithUnpromotedText.insert(entry.key)
        return true
    }

    func workspaceMutationTextRecoveryRecord(for session: DocumentSession) -> WorkspaceMutationTextRecoveryRecord? {
        guard let context = workspaceMutationTextRecoveryContexts[ObjectIdentifier(session)] else { return nil }
        return WorkspaceMutationTextRecoveryRecord(
            id: context.recoveryID, originalURL: context.originalURL, fileKind: context.fileKind,
            source: session.text,
            revision: workspaceMutationTextRecoveryLogicalRevision(for: session, context: context),
            reason: context.reason
        )
    }

    func mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(
        from operationRecords: [WorkspaceMutationOperationRecoveryRecord]
    ) {
        if workspaceMutationTextRecoveryLoadFailed {
            workspaceMutationOperationRecoveryIDsWithUnpromotedText.formUnion(operationRecords.map(\.id))
            return
        }
        var byID = Dictionary(uniqueKeysWithValues: pendingWorkspaceMutationTextRecoveryRecords.map { ($0.id, $0) })
        for bundled in operationRecords.flatMap(\.textRecoveryRecords) {
            if let existing = byID[bundled.id], !workspaceMutationTextRecoveryRecord(bundled, isNewerThan: existing) {
                continue
            }
            byID[bundled.id] = bundled
        }
        pendingWorkspaceMutationTextRecoveryRecords = byID.values.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt < $1.updatedAt : $0.id.uuidString < $1.id.uuidString
        }
        for operationRecord in operationRecords {
            do {
                try promoteBundledWorkspaceMutationTextRecoveryRecords(operationRecord)
                workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(operationRecord.id)
            } catch {
                workspaceMutationOperationRecoveryIDsWithUnpromotedText.insert(operationRecord.id)
                present(error, title: "Could Not Preserve Recovery Copy")
            }
        }
    }

    func promoteBundledWorkspaceMutationTextRecoveryRecords(
        _ operationRecord: WorkspaceMutationOperationRecoveryRecord
    ) throws {
        guard !workspaceMutationTextRecoveryLoadFailed else {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(operationRecord.sourceURL)
        }
        for recoveryID in Set(operationRecord.textRecoveryRecords.map(\.id)).sorted(by: { $0.uuidString < $1.uuidString }) {
            if let newest = newestWorkspaceMutationTextRecoveryRecord(
                recoveryID: recoveryID, operationRecord: operationRecord
            ) {
                try workspaceMutationTextRecoveryStore.upsert(newest)
            }
        }
    }

    func newestWorkspaceMutationTextRecoveryRecord(
        recoveryID: UUID,
        operationRecord: WorkspaceMutationOperationRecoveryRecord
    ) -> WorkspaceMutationTextRecoveryRecord? {
        var candidates = operationRecord.textRecoveryRecords.filter { $0.id == recoveryID }
        candidates.append(contentsOf: pendingWorkspaceMutationTextRecoveryRecords.filter { $0.id == recoveryID })
        var seen: Set<ObjectIdentifier> = []
        for session in workspaceMutationManagedSessions() + Array(workspaceMutationTextRecoverySessions.values)
            where seen.insert(ObjectIdentifier(session)).inserted
        {
            if workspaceMutationTextRecoveryContexts[ObjectIdentifier(session)]?.recoveryID == recoveryID,
               let live = workspaceMutationTextRecoveryRecord(for: session)
            {
                candidates.append(live)
            }
        }
        return candidates.reduce(nil) { newest, candidate in
            guard let newest else { return candidate }
            return workspaceMutationTextRecoveryRecord(newest, isNewerThan: candidate) ? newest : candidate
        }
    }

    func workspaceMutationTextRecoveryRecord(
        _ candidate: WorkspaceMutationTextRecoveryRecord,
        isNewerThan existing: WorkspaceMutationTextRecoveryRecord
    ) -> Bool {
        candidate.revision > existing.revision
            || (candidate.revision == existing.revision && candidate.updatedAt > existing.updatedAt)
    }

    private func validateWorkspaceMutationOperationRecoveryStoreLoaded(at url: URL?) throws {
        guard !workspaceMutationOperationRecoveryLoadFailed else {
            throw AppStateError.workspaceMutationRecoveryUnavailable(
                url ?? workspaceRootURL ?? sessionStateURL(for: shownSession)
                    ?? shownSession.fileURL ?? URL(fileURLWithPath: "/")
            )
        }
    }
}
