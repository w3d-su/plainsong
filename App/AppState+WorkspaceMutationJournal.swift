import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func restoreWorkspaceMutationOperationRecoveryIfNeeded() {
        guard !registry.pendingOpRecoveryRecords.isEmpty else { return }
        let records = registry.pendingOpRecoveryRecords; registry.pendingOpRecoveryRecords.removeAll()
        mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(from: records)
        for record in records {
            registry.opRecoveryRecords[record.id] = record
            do {
                registry.mutationRecoveries[record.id] = try restoreWorkspaceMutationOperationRecovery(record)
            } catch let error as WorkspaceMutationOperationRecoveryError {
                registry.mutationRecoveries[record.id] = .unavailable(.init(record: record, failure: error))
            } catch {
                registry.mutationRecoveries[record.id] = .unavailable(.init(
                    record: record, failure: .rootBookmarkUnavailable(record.sourceURL)
                ))
            }
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func restoreWorkspaceMutationOperationRecovery(_ installedRecord: OpRecord) throws
        -> WorkspaceMutationRecoveryContext
    {
        var isStale = false; let rootURL: URL; let authority: FSRootAuthority
        do {
            rootURL = try URL(
                resolvingBookmarkData: installedRecord.rootBookmarkData,
                options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale
            )
            authority = try FSRootAuthority(rootURL: rootURL, securityScopedURL: rootURL)
        } catch { throw WorkspaceMutationOperationRecoveryError.rootBookmarkUnavailable(installedRecord.sourceURL) }
        guard authority.directoryMutationExpectation == installedRecord.rootExpectation.runtimeValue else {
            throw WorkspaceMutationOperationRecoveryError.rootAuthorityChanged(installedRecord.sourceURL)
        }
        var record = installedRecord
        if isStale {
            let refreshed = try SecurityScopedAccess.withAccess(to: rootURL) {
                try rootURL.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            }
            record = record.replacingRootBookmark(refreshed, rootDisplayURL: authority.canonicalRootURL)
        }
        let restored = restoreRecordBookmarkLocators(record); record = restored.record
        if isStale || restored.didUpdate { try registry.opRecoveryStore.upsert(record) }
        registry.opRecoveryRecords[record.id] = record
        return try workspaceMutationRecoveryContext(
            from: record, rootAuthority: authority, restoredAuthorities: restored.authorities
        )
    }

    func workspaceMutationOperationRecoveryRecord(for recovery: WorkspaceMutationRecoveryContext) throws -> OpRecord {
        if case let .unavailable(context) = recovery { return context.record }
        let payload = recovery.recordPayload
        var textRecords = recovery.remainingSessions.compactMap { workspaceMutationTextRecoveryRecord(for: $0) }
        if let existing = registry.opRecoveryRecords[recovery.id] {
            if textRecords.isEmpty, !existing.textRecoveryRecords.isEmpty { textRecords = existing.textRecoveryRecords }
            return existing.replacingPayload(
                payload,
                textRecoveryRecords: adjustedTextRecoveryRecords(textRecords, for: recovery)
            )
        }
        let rootAuthority: FSRootAuthority = switch recovery {
        case let .creation(ctx): ctx.destination.rootAuthority
        case let .relocation(ctx): ctx.source.rootAuthority
        case let .trash(ctx): ctx.source.rootAuthority
        case let .unavailable(ctx): throw WorkspaceMutationOperationRecoveryError
            .rootBookmarkUnavailable(ctx.record.sourceURL)
        }
        let bookmarkData = try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            try rootAuthority.securityScopedURL.bookmarkData(
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
            )
        }
        return .init(
            id: recovery.id, updatedAt: Date(), rootBookmarkData: bookmarkData,
            rootDisplayURL: rootAuthority.canonicalRootURL,
            rootExpectation: rootAuthority.directoryMutationExpectation.recordExpectation,
            payload: payload, textRecoveryRecords: adjustedTextRecoveryRecords(textRecords, for: recovery)
        )
    }

    func workspaceMutationRecoveryContext(
        from record: OpRecord, rootAuthority: FSRootAuthority, restoredAuthorities auth: RestoredRecoveryAuthorities
    ) throws -> WorkspaceMutationRecoveryContext {
        for path in record.payload.relativePaths {
            _ = try rootAuthority.location(relativePath: path)
        }
        switch record.payload {
        case var .creation(data):
            data.destinationParentAuthorityExpectation = data.destinationLocatorParentExpectation
            data.isPlanned = data.isPlanned ?? false
            return try .creation(.init(
                id: record.id, destination: rootAuthority.location(relativePath: data.destinationRelativePath),
                data: data, locations: auth.locations
            ))
        case var .relocation(data):
            data.sourceParentAuthorityExpectation = data.sourceLocatorParentExpectation
            data.destinationParentAuthorityExpectation = data.destinationLocatorParentExpectation
            return try .relocation(.init(
                id: record.id, source: rootAuthority.location(relativePath: data.sourceRelativePath),
                destination: rootAuthority.location(relativePath: data.destinationRelativePath),
                data: data, locations: auth.locations, records: [], remainingSessionIDs: []
            ))
        case var .trash(data):
            data.sourceParentAuthorityExpectation = data.sourceLocatorParentExpectation
            if let displayURL = auth.reportedTrashDisplayURL { data.reportedTrashURL = displayURL }
            return try .trash(.init(
                id: record.id, source: rootAuthority.location(relativePath: data.sourceRelativePath),
                data: data, locations: auth.locations, records: [], remainingSessionIDs: []
            ))
        }
    }

    func persistAndInstallWorkspaceMutationRecovery(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try persistWorkspaceMutationRecoveryIntent(recovery); registry.mutationRecoveries[recovery.id] = recovery
    }

    func persistWorkspaceMutationRecoveryIntent(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try validateOperationRecoveryStoreLoaded(at: recovery.sourceURL)
        let record = try workspaceMutationOperationRecoveryRecord(for: recovery)
        registry.opRecoveryRecords[recovery.id] = record; try registry.opRecoveryStore.upsert(record)
    }

    func persistWorkspaceMutationRecoveryUpdate(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try persistAndInstallWorkspaceMutationRecovery(recovery)
    }

    func removePersistedWorkspaceMutationRecovery(id: UUID) throws {
        try validateOperationRecoveryStoreLoaded(at: registry.opRecoveryRecords[id]?.sourceURL)
        if registry.textRecoveryLoadFailed, let rec = registry.opRecoveryRecords[id], !rec.textRecoveryRecords.isEmpty {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(rec.sourceURL)
        }
        if registry.unpromotedTextOpIDs.contains(id), let record = registry.opRecoveryRecords[id] {
            try promoteBundledWorkspaceMutationTextRecoveryRecords(record); registry.unpromotedTextOpIDs.remove(id)
        }
        do { try registry.opRecoveryStore.remove(id: id) } catch {
            if let record = registry.opRecoveryRecords[id] { try? registry.opRecoveryStore.upsert(record) }
            throw error
        }
        registry.opRecoveryRecords[id] = nil
    }

    func ensureWorkspaceMutationRecoveryTextIsDurable(_ recovery: WorkspaceMutationRecoveryContext) throws {
        for session in recovery.remainingSessions {
            guard let ctx = registry[session].textRecoveryContext,
                  ctx.persistedRevision != workspaceMutationTextRecoveryLogicalRevision(for: session, context: ctx)
            else { continue }
            try persistWorkspaceMutationTextRecovery(for: session)
        }
    }

    func ensureMutationRecoveryTextDurableOrFallback(
        _ recovery: WorkspaceMutationRecoveryContext, onFallback: () -> Void,
        indeterminateURL: URL, indeterminateFailure: WorkspaceItemMutationFailure
    ) throws {
        do { try ensureWorkspaceMutationRecoveryTextIsDurable(recovery) } catch {
            presentError(title: "Could Not Preserve Workspace Recovery") {
                try persistWorkspaceMutationRecoveryIntent(recovery)
            }
            registry.unpromotedTextOpIDs.insert(recovery.id); onFallback()
            throw MutErr.indeterminateOperation(indeterminateURL, indeterminateFailure)
        }
    }

    func finalizeAndRemoveMutationRecovery(
        id: UUID, verifiedRecovery: WorkspaceMutationRecoveryContext, onCleanupFailure: () -> Void,
        indeterminateURL: URL, indeterminateFailure: WorkspaceItemMutationFailure
    ) throws {
        registry.unpromotedTextOpIDs.remove(id)
        do {
            try removePersistedWorkspaceMutationRecovery(id: id)
            clearInstalledWorkspaceMutationRecovery(id: id, knownRecovery: verifiedRecovery)
        } catch { onCleanupFailure(); throw MutErr.indeterminateOperation(indeterminateURL, indeterminateFailure) }
    }

    @discardableResult
    func persistWorkspaceMutationTextRecoveryInOperationBundle(
        for session: DocumentSession, latestRecord: TextRecord? = nil
    ) throws -> Bool {
        try validateOperationRecoveryStoreLoaded(at: sessionStateURL(for: session) ?? session.fileURL)
        guard let ctx = registry[session].textRecoveryContext,
              let latest = latestRecord ?? workspaceMutationTextRecoveryRecord(for: session),
              let entry = registry.opRecoveryRecords.sorted(by: { $0.key.uuidString < $1.key.uuidString })
                  .first(where: { $0.value.textRecoveryRecords.contains { $0.id == ctx.recoveryID } })
        else { return false }
        var bundled = entry.value.textRecoveryRecords
        if let idx = bundled.firstIndex(where: { $0.id == ctx.recoveryID }),
           workspaceMutationTextRecoveryRecord(latest, isNewerThan: bundled[idx])
        {
            bundled[idx] = latest
            let updated = entry.value.replacingPayload(entry.value.payload, textRecoveryRecords: bundled)
            try registry.opRecoveryStore.upsert(updated); registry.opRecoveryRecords[entry.key] = updated
        }
        registry.unpromotedTextOpIDs.insert(entry.key); return true
    }

    func workspaceMutationTextRecoveryRecord(for session: DocumentSession) -> TextRecord? {
        guard let ctx = registry[session].textRecoveryContext else { return nil }
        return .init(
            id: ctx.recoveryID, originalURL: ctx.originalURL, fileKind: ctx.fileKind, source: session.text,
            revision: workspaceMutationTextRecoveryLogicalRevision(for: session, context: ctx), reason: ctx.reason
        )
    }

    func mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(from operationRecords: [OpRecord]) {
        if registry.textRecoveryLoadFailed {
            registry.unpromotedTextOpIDs.formUnion(operationRecords.map(\.id)); return
        }
        var byID = Dictionary(uniqueKeysWithValues: registry.pendingTextRecoveryRecords.map { ($0.id, $0) })
        for bundled in operationRecords.flatMap(\.textRecoveryRecords) {
            if let existing = byID[bundled.id],
               !workspaceMutationTextRecoveryRecord(bundled, isNewerThan: existing) { continue }
            byID[bundled.id] = bundled
        }
        registry.pendingTextRecoveryRecords = byID.values.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt < $1.updatedAt : $0.id.uuidString < $1.id.uuidString
        }
        for opRecord in operationRecords {
            do {
                try promoteBundledWorkspaceMutationTextRecoveryRecords(opRecord)
                registry.unpromotedTextOpIDs.remove(opRecord.id)
            } catch {
                registry.unpromotedTextOpIDs.insert(opRecord.id); present(
                    error,
                    title: "Could Not Preserve Recovery Copy"
                )
            }
        }
    }

    func promoteBundledWorkspaceMutationTextRecoveryRecords(_ operationRecord: OpRecord) throws {
        guard !registry.textRecoveryLoadFailed else {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(operationRecord.sourceURL)
        }
        for recoveryID in Set(operationRecord.textRecoveryRecords.map(\.id))
            .sorted(by: { $0.uuidString < $1.uuidString })
        {
            if let newest = newestTextRecoveryRecord(recoveryID: recoveryID, operationRecord: operationRecord) {
                try registry.textRecoveryStore.upsert(newest)
            }
        }
    }

    private func newestTextRecoveryRecord(recoveryID: UUID, operationRecord: OpRecord) -> TextRecord? {
        var candidates = operationRecord.textRecoveryRecords.filter { $0.id == recoveryID }
            + registry.pendingTextRecoveryRecords.filter { $0.id == recoveryID }
        var seen: Set<ObjectIdentifier> = []
        for session in workspaceMutationManagedSessions() + Array(registry.textRecoverySessions.values)
            where seen.insert(ObjectIdentifier(session)).inserted
        {
            if registry[session].textRecoveryContext?.recoveryID == recoveryID,
               let live = workspaceMutationTextRecoveryRecord(for: session)
            { candidates.append(live) }
        }
        return candidates.reduce(nil) { newest, candidate in
            guard let newest else { return candidate }
            return workspaceMutationTextRecoveryRecord(newest, isNewerThan: candidate) ? newest : candidate
        }
    }

    private func adjustedTextRecoveryRecords(_ records: [TextRecord],
                                             for recovery: WorkspaceMutationRecoveryContext) -> [TextRecord]
    {
        guard case let .relocation(ctx) = recovery, ctx.sessionCommitState == .committed else { return records }
        let now = Date()
        return records.map { rec in
            guard let reloc = ctx.records.first(where: { $0.oldURL.matchesPath(rec.originalURL) }) else { return rec }
            return rec.replacingOriginalURL(reloc.newURL, updatedAt: now)
        }
    }

    func workspaceMutationTextRecoveryRecord(_ candidate: TextRecord, isNewerThan existing: TextRecord) -> Bool {
        candidate.revision > existing
            .revision || (candidate.revision == existing.revision && candidate.updatedAt > existing.updatedAt)
    }

    func verifyUnexpectedMutationEntryRestored(
        expected: (FSLocation, ItemExp?), cleared: (FSLocation, ItemExp?),
        actual: ItemExp, failureURL: URL, reason: WorkspaceItemMutationFailure
    ) throws {
        let expectedOK = mutationExpectationState(at: expected.0, expecting: actual, parent: expected.1) == .expected
        let clearedOK = mutationLocationClear(mutationExpectationState(
            at: cleared.0,
            expecting: actual,
            parent: cleared.1
        ))
        guard expectedOK, clearedOK else { throw MutErr.indeterminateOperation(failureURL, reason) }
    }

    func prepareRecoveredSessionImageAuthorities(
        for targets: [RecoveryAuthorityTarget]
    ) throws -> [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] {
        var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for target in targets {
            prepared[ObjectIdentifier(target.session)] = try prepareEditorImageAssetDocumentAuthority(
                at: target.location, expecting: target.identity
            )
        }
        return prepared
    }

    func finalizeRecoveredSessionAuthorities(
        _ prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority],
        recoveryID: UUID, sessions: [DocumentSession]
    ) throws {
        for session in sessions {
            if let auth = prepared[ObjectIdentifier(session)] { registry[session].imageAssetAuthority = .init(auth) }
        }
        try releaseWorkspaceMutationRecovery(id: recoveryID)
        clearResolvedWorkspaceMutationTextRecovery(for: sessions)
    }

    func persistAndInstallOrRetainRecovery(_ recovery: WorkspaceMutationRecoveryContext, failureTitle: String) {
        do { try persistAndInstallWorkspaceMutationRecovery(recovery) } catch {
            registry.mutationRecoveries[recovery.id] = recovery; present(error, title: failureTitle)
        }
    }

    private func validateOperationRecoveryStoreLoaded(at url: URL?) throws {
        guard !registry.opRecoveryLoadFailed else {
            throw AppStateError.workspaceMutationRecoveryUnavailable(
                url ?? workspaceRootURL ?? sessionStateURL(for: shownSession) ?? shownSession
                    .fileURL ?? URL(fileURLWithPath: "/")
            )
        }
    }
}
