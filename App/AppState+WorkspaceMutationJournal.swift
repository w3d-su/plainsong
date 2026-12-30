import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor extension AppState {
    func restoreWorkspaceMutationOperationRecoveryIfNeeded() {
        let reg = registry; guard !reg.pendingWorkspaceMutationOperationRecoveryRecords.isEmpty else { return }
        let records = reg.pendingWorkspaceMutationOperationRecoveryRecords
        reg.pendingWorkspaceMutationOperationRecoveryRecords.removeAll()
        mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(from: records)
        for record in records {
            reg.workspaceMutationOperationRecoveryRecords[record.id] = record
            do {
                reg.workspaceMutationRecoveries[record.id] = try restoreWorkspaceMutationOperationRecovery(record)
            } catch let error as WorkspaceMutationOperationRecoveryError {
                reg.workspaceMutationRecoveries[record.id] = .unavailable(record: record, failure: error)
            } catch {
                reg.workspaceMutationRecoveries[record.id] = .unavailable(
                    record: record, failure: .rootBookmarkUnavailable(record.sourceURL)
                )
            }
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func restoreWorkspaceMutationOperationRecovery(
        _ installedRecord: OpRecord
    ) throws -> WorkspaceMutationRecoveryContext {
        let access = ProductionMutationBookmarkAccess(), resolved: WorkspaceMutationBookmarkResolution
        let authority: FSRootAuthority
        do {
            resolved = try access.resolveBookmark(installedRecord.rootBookmarkData)
            authority = try FSRootAuthority(rootURL: resolved.fileURL, securityScopedURL: resolved.fileURL)
        } catch { throw WorkspaceMutationOperationRecoveryError.rootBookmarkUnavailable(installedRecord.sourceURL) }
        guard authority.directoryMutationExpectation == installedRecord.rootExpectation.runtimeValue else {
            throw WorkspaceMutationOperationRecoveryError.rootAuthorityChanged(installedRecord.sourceURL)
        }
        var record = installedRecord
        if resolved.isStale {
            let refreshed = try access.makeBookmark(for: resolved.fileURL)
            record = OpRecord(id: record.id, updatedAt: Date(), rootBookmarkData: refreshed,
                              rootDisplayURL: authority.canonicalRootURL, rootExpectation: record.rootExpectation,
                              payload: record.payload, textRecoveryRecords: record.textRecoveryRecords)
        }
        let restored = restoreRecordBookmarkLocators(record); record = restored.record
        if resolved.isStale || restored
            .didUpdate { try registry.workspaceMutationOperationRecoveryStore.upsert(record) }
        registry.workspaceMutationOperationRecoveryRecords[record.id] = record
        return try workspaceMutationRecoveryContext(from: record, rootAuthority: authority,
                                                    restoredAuthorities: restored.authorities)
    }

    func workspaceMutationOperationRecoveryRecord(for recovery: WorkspaceMutationRecoveryContext) throws -> OpRecord {
        if case let .unavailable(rec, _) = recovery { return rec }
        let payload = recovery.recordPayload, reg = registry
        var textRecords = recovery.remainingSessions.compactMap { workspaceMutationTextRecoveryRecord(for: $0) }
        if let existing = reg.workspaceMutationOperationRecoveryRecords[recovery.id] {
            if textRecords.isEmpty, !existing.textRecoveryRecords.isEmpty { textRecords = existing.textRecoveryRecords }
            return existing.replacingPayload(payload,
                                             textRecoveryRecords: adjustedTextRecoveryRecords(
                                                 textRecords,
                                                 for: recovery
                                             ))
        }
        let rootAuthority: FSRootAuthority = switch recovery {
        case let .creation(ctx): ctx.destination.rootAuthority
        case let .relocation(ctx): ctx.source.rootAuthority
        case let .trash(ctx): ctx.source.rootAuthority
        case let .unavailable(rec, _): throw WorkspaceMutationOperationRecoveryError
            .rootBookmarkUnavailable(rec.sourceURL)
        }
        let bookmarkData = try ProductionMutationBookmarkAccess().makeBookmark(for: rootAuthority.securityScopedURL)
        return .init(id: recovery.id, updatedAt: Date(), rootBookmarkData: bookmarkData,
                     rootDisplayURL: rootAuthority.canonicalRootURL,
                     rootExpectation: rootAuthority.directoryMutationExpectation.recordExpectation,
                     payload: payload, textRecoveryRecords: adjustedTextRecoveryRecords(textRecords, for: recovery))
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
            return try .trash(.init(id: record.id,
                                    source: rootAuthority.location(relativePath: data.sourceRelativePath),
                                    data: data, locations: auth.locations, records: [], remainingSessionIDs: []))
        }
    }

    func persistWorkspaceMutationRecoveryIntent(_ recovery: WorkspaceMutationRecoveryContext) throws {
        let reg = registry; try validateOperationRecoveryStoreLoaded(at: recovery.sourceURL)
        let record = try workspaceMutationOperationRecoveryRecord(for: recovery)
        reg.workspaceMutationOperationRecoveryRecords[recovery.id] = record
        try reg.workspaceMutationOperationRecoveryStore.upsert(record)
    }

    func persistWorkspaceMutationRecoveryUpdate(_ recovery: WorkspaceMutationRecoveryContext) throws {
        try persistWorkspaceMutationRecoveryIntent(recovery)
        registry.workspaceMutationRecoveries[recovery.id] = recovery
    }

    func removePersistedWorkspaceMutationRecovery(id: UUID) throws {
        let reg = registry
        try validateOperationRecoveryStoreLoaded(at: reg.workspaceMutationOperationRecoveryRecords[id]?.sourceURL)
        if reg.workspaceMutationTextRecoveryLoadFailed,
           let rec = reg.workspaceMutationOperationRecoveryRecords[id], !rec.textRecoveryRecords.isEmpty
        { throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(rec.sourceURL) }
        if reg.workspaceMutationOperationRecoveryIDsWithUnpromotedText.contains(id),
           let record = reg.workspaceMutationOperationRecoveryRecords[id]
        {
            try promoteBundledWorkspaceMutationTextRecoveryRecords(record)
            reg.workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(id)
        }
        do { try reg.workspaceMutationOperationRecoveryStore.remove(id: id) } catch {
            if let record = reg.workspaceMutationOperationRecoveryRecords[id] {
                try? reg.workspaceMutationOperationRecoveryStore.upsert(record)
            }
            throw error
        }
        reg.workspaceMutationOperationRecoveryRecords[id] = nil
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
            registry.workspaceMutationOperationRecoveryIDsWithUnpromotedText.insert(recovery.id); onFallback()
            throw MutErr.indeterminateOperation(indeterminateURL, indeterminateFailure)
        }
    }

    func finalizeAndRemoveMutationRecovery(
        id: UUID, verifiedRecovery: WorkspaceMutationRecoveryContext, onCleanupFailure: () -> Void,
        indeterminateURL: URL, indeterminateFailure: WorkspaceItemMutationFailure
    ) throws {
        registry.workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(id)
        do {
            try removePersistedWorkspaceMutationRecovery(id: id)
            clearInstalledWorkspaceMutationRecovery(id: id, knownRecovery: verifiedRecovery)
        } catch { onCleanupFailure(); throw MutErr.indeterminateOperation(indeterminateURL, indeterminateFailure) }
    }

    @discardableResult func persistWorkspaceMutationTextRecoveryInOperationBundle(
        for session: DocumentSession, latestRecord: TextRecord? = nil
    ) throws -> Bool {
        let reg = registry
        try validateOperationRecoveryStoreLoaded(at: sessionStateURL(for: session) ?? session.fileURL)
        guard let ctx = reg[session].textRecoveryContext,
              let latest = latestRecord ?? workspaceMutationTextRecoveryRecord(for: session),
              let entry = reg.workspaceMutationOperationRecoveryRecords
                  .sorted(by: { $0.key.uuidString < $1.key.uuidString })
                  .first(where: { $0.value.textRecoveryRecords.contains { $0.id == ctx.recoveryID } })
        else { return false }
        var bundled = entry.value.textRecoveryRecords
        if let idx = bundled.firstIndex(where: { $0.id == ctx.recoveryID }),
           workspaceMutationTextRecoveryRecord(latest, isNewerThan: bundled[idx])
        {
            bundled[idx] = latest
            let updated = entry.value.replacingPayload(entry.value.payload, textRecoveryRecords: bundled)
            try reg.workspaceMutationOperationRecoveryStore.upsert(updated)
            reg.workspaceMutationOperationRecoveryRecords[entry.key] = updated
        }
        reg.workspaceMutationOperationRecoveryIDsWithUnpromotedText.insert(entry.key); return true
    }

    func workspaceMutationTextRecoveryRecord(for session: DocumentSession) -> TextRecord? {
        registry[session].textRecoveryContext.map { ctx in
            .init(id: ctx.recoveryID, originalURL: ctx.originalURL, fileKind: ctx.fileKind, source: session.text,
                  revision: workspaceMutationTextRecoveryLogicalRevision(for: session, context: ctx),
                  reason: ctx.reason)
        }
    }

    func mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(from operationRecords: [OpRecord]) {
        let reg = registry
        if reg.workspaceMutationTextRecoveryLoadFailed {
            reg.workspaceMutationOperationRecoveryIDsWithUnpromotedText.formUnion(operationRecords.map(\.id)); return
        }
        var byID = Dictionary(uniqueKeysWithValues: reg.pendingWorkspaceMutationTextRecoveryRecords.map { ($0.id, $0) })
        for bundled in operationRecords.flatMap(\.textRecoveryRecords) {
            if let existing = byID[bundled.id], !workspaceMutationTextRecoveryRecord(bundled, isNewerThan: existing) {
                continue
            }
            byID[bundled.id] = bundled
        }
        reg.pendingWorkspaceMutationTextRecoveryRecords = sortRecoveryRecords(Array(byID.values))
        for opRecord in operationRecords {
            do {
                try promoteBundledWorkspaceMutationTextRecoveryRecords(opRecord)
                reg.workspaceMutationOperationRecoveryIDsWithUnpromotedText.remove(opRecord.id)
            } catch {
                reg.workspaceMutationOperationRecoveryIDsWithUnpromotedText.insert(opRecord.id)
                present(error, title: "Could Not Preserve Recovery Copy")
            }
        }
    }

    func promoteBundledWorkspaceMutationTextRecoveryRecords(_ operationRecord: OpRecord) throws {
        let reg = registry
        guard !reg.workspaceMutationTextRecoveryLoadFailed else {
            throw WorkspaceMutationOperationRecoveryError.textRecoveryUnavailable(operationRecord.sourceURL)
        }
        for recoveryID in Set(operationRecord.textRecoveryRecords.map(\.id))
            .sorted(by: { $0.uuidString < $1.uuidString })
        {
            var candidates = operationRecord.textRecoveryRecords.filter { $0.id == recoveryID }
                + reg.pendingWorkspaceMutationTextRecoveryRecords.filter { $0.id == recoveryID }
            for session in reg.sessions(from: RegistrySessionSource.allManaged + [.textRecovery])
                where reg[session].textRecoveryContext?.recoveryID == recoveryID
            {
                if let live = workspaceMutationTextRecoveryRecord(for: session) { candidates.append(live) }
            }
            let newest = candidates.reduce(nil as TextRecord?) { best, cand in
                guard let best else { return cand }
                return workspaceMutationTextRecoveryRecord(best, isNewerThan: cand) ? best : cand
            }
            if let newest { try reg.workspaceMutationTextRecoveryStore.upsert(newest) }
        }
    }

    private func adjustedTextRecoveryRecords(
        _ records: [TextRecord], for recovery: WorkspaceMutationRecoveryContext
    ) -> [TextRecord] {
        guard case let .relocation(ctx) = recovery, ctx.sessionCommitState == .committed else { return records }
        let now = Date()
        return records.map { rec in
            guard let hit = ctx.records.first(where: { $0.oldURL.matchesPath(rec.originalURL) }) else { return rec }
            return .init(id: rec.id, originalURL: hit.newURL, fileKind: FileKind(url: hit.newURL) ?? rec.fileKind,
                         source: rec.source, revision: rec.revision, updatedAt: now, reason: rec.reason)
        }
    }

    func workspaceMutationTextRecoveryRecord(_ candidate: TextRecord, isNewerThan existing: TextRecord) -> Bool {
        candidate.revision > existing.revision
            || (candidate.revision == existing.revision && candidate.updatedAt > existing.updatedAt)
    }

    func verifyUnexpectedMutationEntryRestored(
        expected: (FSLocation, ItemExp?), cleared: (FSLocation, ItemExp?),
        actual: ItemExp, failureURL: URL, reason: WorkspaceItemMutationFailure
    ) throws {
        guard mutationExpectationState(at: expected.0, expecting: actual, parent: expected.1) == .expected,
              mutationLocationClear(mutationExpectationState(at: cleared.0, expecting: actual, parent: cleared.1))
        else { throw MutErr.indeterminateOperation(failureURL, reason) }
    }

    func prepareRecoveredSessionImageAuthorities(
        for targets: [RecoveryAuthorityTarget]
    ) throws -> [ObjectIdentifier: PrepImgAuth] {
        var prepared: [ObjectIdentifier: PrepImgAuth] = [:]
        for target in targets {
            prepared[ObjectIdentifier(target.session)] = try prepareEditorImageAssetDocumentAuthority(
                at: target.location, expecting: target.identity
            )
        }
        return prepared
    }

    func finalizeRecoveredSessionAuthorities(
        _ prepared: [ObjectIdentifier: PrepImgAuth], recoveryID: UUID, sessions: [DocumentSession]
    ) throws {
        for session in sessions {
            if let auth = prepared[ObjectIdentifier(session)] { registry[session].imageAssetAuthority = auth }
        }
        try releaseWorkspaceMutationRecovery(id: recoveryID); clearResolvedWorkspaceMutationTextRecovery(for: sessions)
    }

    func persistAndInstallOrRetainRecovery(_ recovery: WorkspaceMutationRecoveryContext, failureTitle: String) {
        do { try persistWorkspaceMutationRecoveryUpdate(recovery) } catch {
            registry.workspaceMutationRecoveries[recovery.id] = recovery; present(error, title: failureTitle)
        }
    }

    private func validateOperationRecoveryStoreLoaded(at url: URL?) throws {
        guard !registry.workspaceMutationOperationRecoveryLoadFailed else {
            let fallback = url ?? workspaceRootURL ?? sessionStateURL(for: shownSession)
                ?? shownSession.fileURL ?? URL(fileURLWithPath: "/")
            throw AppStateError.workspaceMutationRecoveryUnavailable(fallback)
        }
    }
}
