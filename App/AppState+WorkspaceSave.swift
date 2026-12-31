import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ManagedSessionWriteContext {
    let location: FSLocation, expectedIdentity: WSFileID, expectation: WorkspaceNoFollowFileWriteExpectation
}

@MainActor struct PreparedAutosave {
    private let sessionIdentity: ObjectIdentifier, version: Int, content: WorkspacePreparedMarkdownSave

    static func prepare(for session: DocumentSession) async -> Self? {
        let text = session.text; guard session.isDirty, text.utf8.count >= 512 * 1024 else { return nil }
        let saved = session.savedText, version = session.version
        let content = await Task.detached(priority: .utility) {
            WorkspacePreparedMarkdownSave(text: text, previousText: saved)
        }.value
        return Self(sessionIdentity: ObjectIdentifier(session), version: version, content: content)
    }

    func content(for session: DocumentSession) -> WorkspacePreparedMarkdownSave? {
        sessionIdentity == ObjectIdentifier(session) && version == session.version ? content : nil
    }
}

struct SessionBackgroundTask { let token: UUID, task: Task<Void, Never> }

@MainActor extension AppState {
    func saveBlockingError(
        for session: DocumentSession, at url: URL, requiresWriteAuthority: Bool, includesSaveAsPanel: Bool = true
    ) -> Error? {
        let rec = registry[session], urlRec = registry[url]
        if rec.hasMutationWriteFence || rec.hasIndeterminateMutation || (includesSaveAsPanel && rec.isSaveAsPanelOpen) {
            return AppStateError.workspaceMutationInProgress(url)
        }
        if hasPendingEditorSource(for: session) { return AppStateError.pendingEditorSource(url) }
        if let ind = rec.indeterminateWrite {
            return MarkdownFileStoreError.writeRequiresReconciliation(
                rec.indeterminateWriteContext?.location.fileURL ?? url, ind
            )
        }
        if urlRec.isDetached || registry.connectedWindows.contains(where: {
            $0.missingFilePrompt?.fileURL.matchesPath(url) == true
        }) { return AppStateError.missingFile(url) }
        if requiresWriteAuthority, managedSessionWriteContext(for: session) == nil {
            return AppStateError.invalidSessionIdentity(url)
        }
        let hasExt = registry.connectedWindows.contains { $0.externalChangePrompt?.fileURL.matchesPath(url) == true }
        if urlRec.hasExternalConflict || hasExt || rec.externalReloadTask != nil
            || rec.pendingExternalReloadApplication != nil || urlRec.deferredExternalResolution != nil
            || rec.externalDiskInspectionTask != nil { return AppStateError.unresolvedExternalChange(url) }
        return nil
    }

    func save(session: DocumentSession, preparedAutosave: PreparedAutosave? = nil) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: sessionStateURL(for: session) ?? session.fileURL)
        guard session.fileURL != nil, let url = sessionStateURL(for: session) else { return }
        if let err = saveBlockingError(for: session, at: url, requiresWriteAuthority: true) { throw err }
        guard let ctx = managedSessionWriteContext(for: session)
        else { throw AppStateError.invalidSessionIdentity(url) }
        cancelAutosave(for: session); registry.isSaving = true
        defer { registry.isSaving = false; registry.noteMenuEnablementDidChange() }
        let text = session.text, id = ObjectIdentifier(session), dest = ctx.location.fileURL
        if hasConflictingPhysicalSessionOwnership(ctx.expectedIdentity, excluding: session) {
            throw AppStateError.duplicateSessionOwnership(url)
        }
        let outcome = try performAnchoredFileSave(text: text, at: ctx.location, expecting: ctx.expectation,
                                                  prepared: preparedAutosave?.content(for: session))
        let cleanup: WorkspaceDurableFileWrite, digest: String
        switch outcome {
        case let .committedAndDurable(res):
            digest = res.sha256Digest ?? Self.contentHash(text); cleanup = res
            registry.set(\.indeterminateWrite, nil, for: id); registry[id].indeterminateWriteContext = nil
            var imgAuth: PrepImgAuth?
            if res.metadata.identity != ctx.expectedIdentity, let ret = registry[session].imageAssetAuthority,
               ret.matches(location: ctx.location, identity: ctx.expectedIdentity)
            { imgAuth = try? withScopedImageLoc(ctx.location) { try ret.rebind(expected: res.metadata.identity) } }
            adoptAnchoredFileBinding(
                .init(location: ctx.location, identity: res.metadata.identity, sha256Digest: digest),
                for: session, preparedImageAssetAuthority: imgAuth
            )
        case let .notCommitted(res):
            if res.reason == .changedIdentity || res.reason == .changedContent { handleExternalChange(for: session) }
            throw notCommittedFileWriteError(res, destinationURL: dest)
        case let .committedButIndeterminate(res):
            registry.set(\.indeterminateWrite, res, for: id)
            registry[id].indeterminateWriteContext = .init(location: ctx.location,
                                                           preparedSHA256Digest: Self.contentHash(text))
            cancelAutosave(for: session); refreshIndeterminateFileWriteReconciliation(for: session)
            throw MarkdownFileStoreError.writeRequiresReconciliation(dest, res)
        }
        session.markSaved(text: text, url: dest); _ = clearWorkspaceMutationTextRecovery(for: session)
        registry.sessionPolicy.updateDirtyState(for: dest, isDirty: false); registry.setDetached(false, for: dest)
        registry[dest].lastKnownDiskHash = digest; registry[dest].lastKnownDiskModificationDate = nil
        presentCommittedFileWriteCleanup(cleanup, destinationURL: dest)
    }

    private func managedSessionWriteContext(for session: DocumentSession) -> ManagedSessionWriteContext? {
        if let bind = anchoredSessionFileBinding(for: session) {
            return .init(location: bind.location, expectedIdentity: bind.identity,
                         expectation: .existingContent(bind.identity, sha256Digest: bind.sha256Digest))
        }
        if case let .proven(pr)? = registry[session].unanchoredOwnershipProof {
            return .init(location: pr.location, expectedIdentity: pr.identity,
                         expectation: .existingContent(pr.identity, sha256Digest: pr.sha256Digest))
        }
        return nil
    }

    func performAnchoredFileSave(
        text: String, at location: FSLocation, expecting exp: WorkspaceNoFollowFileWriteExpectation,
        prepared: WorkspacePreparedMarkdownSave? = nil
    ) throws -> WorkspaceFileWriteOutcome {
        if let ov = registry.anchoredFileSaveOverride { return try ov(text, location, exp) }
        if let prepared { return try registry.fileStore.save(prepared, at: location, expecting: exp) }
        return try registry.fileStore.save(text: text, at: location, expecting: exp)
    }

    func notCommittedFileWriteError(_ result: WorkspaceNotCommittedFileWrite,
                                    destinationURL: URL) -> MarkdownFileStoreError
    {
        retainFileWriteArtifactNotice(destinationURL: destinationURL, committed: false, state: result.artifactState)
        return .notCommitted(result, destinationURL: destinationURL)
    }

    func presentCommittedFileWriteCleanup(_ result: WorkspaceDurableFileWrite, destinationURL: URL) {
        guard result.cleanupState != .none else { return }
        retainCommittedFileWriteCleanupNotice(result, destinationURL: destinationURL)
        present(MarkdownFileStoreError.committedWithCleanupRequired(destinationURL, result),
                title: "File Saved; Cleanup Required")
    }

    func retainCommittedFileWriteCleanupNotice(_ result: WorkspaceDurableFileWrite, destinationURL: URL) {
        retainFileWriteArtifactNotice(destinationURL: destinationURL, committed: true, state: result.cleanupState)
    }

    private func retainFileWriteArtifactNotice(
        destinationURL: URL,
        committed: Bool,
        state: WorkspaceFileWriteArtifactState
    ) {
        guard state != .none else { return }
        let notice = FileWriteArtifactNotice(destinationURL: destinationURL.standardizedFileURL,
                                             destinationWasCommitted: committed, artifactState: state)
        guard !registry.fileWriteArtifactNotices.contains(notice) else { return }
        registry.fileWriteArtifactNotices.append(notice); KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
    }

    func acknowledgeFileWriteArtifactNotice(id: FileWriteArtifactNotice.ID) {
        registry.fileWriteArtifactNotices.removeAll { $0.id == id }; KeyWindowRouter.shared.routeNotice(id, owner: nil)
    }

    @discardableResult func flushAutosaveIfNeeded() -> Set<ObjectIdentifier> {
        let sessions = registry.sessions(from: [.windowDocuments, .warmCache, .retired]).sorted {
            ($0.fileURL?.absoluteString ?? "").utf8.lexicographicallyPrecedes(($1.fileURL?.absoluteString ?? "").utf8)
        }
        var failed: Set<ObjectIdentifier> = []
        for ses in sessions where ses.isDirty && canAutosave(session: ses) {
            do { try save(session: ses) } catch {
                failed.insert(ObjectIdentifier(ses)); present(error, title: "Could Not Save Changes", for: ses)
            }
        }
        return failed
    }

    func scheduleAutosave() {
        scheduleAutosave(for: shownSession)
    }

    func scheduleAutosave(for session: DocumentSession) {
        let isHomeCurrent = session === shownSession && KeyWindowRouter.shared.isHome(self)
        cancelBackgroundAutosave(for: session); if isHomeCurrent { registry.autosaveTask?.cancel() }
        guard isHomeCurrent || session.isDirty, canAutosave(session: session) else { return }
        guard isHomeCurrent else { scheduleBackgroundAutosave(for: session); return }
        let delay = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        registry.autosaveTask = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard !Task.isCancelled, let self, let session, shownSession === session else { return }
            let prep = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, shownSession === session else { return }; registry.autosaveTask = nil
            guard session.isDirty, canAutosave(session: session) else { return }
            presentError(title: "Autosave Failed") { try save(session: session, preparedAutosave: prep) }
        }
    }

    func moveCurrentAutosaveToBackground(for session: DocumentSession) {
        guard session === shownSession else { return }
        guard KeyWindowRouter.shared.isHome(self) else {
            if session.isDirty, registry[session].autosaveTask == nil { scheduleAutosave(for: session) }; return
        }
        let reschedule = registry.autosaveTask != nil && session.isDirty
        registry.autosaveTask?.cancel(); registry.autosaveTask = nil
        if reschedule, registry[session].autosaveTask == nil { scheduleBackgroundAutosave(for: session) }
    }

    private func scheduleBackgroundAutosave(for session: DocumentSession) {
        cancelBackgroundAutosave(for: session); guard session.isDirty, canAutosave(session: session) else { return }
        let id = ObjectIdentifier(session), token = UUID()
        let delay = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        let task = Task { @MainActor [weak self, weak registry, weak session] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let registry, let session, !Task.isCancelled,
                  registry[id].autosaveTask?.token == token else { return }
            let prep = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, registry[id].autosaveTask?.token == token else { return }
            registry[id].autosaveTask = nil; let fac = self ?? KeyWindowRouter.shared.home(for: registry)
                ?? KeyWindowRouter.shared.closedOwner(for: registry)
                ?? WorkspaceSceneReopener.shared.knownOwner.flatMap { $0.registry === registry ? $0 : nil }
            guard let fac, session.isDirty, fac.canAutosave(session: session) else { return }
            do { try fac.save(session: session, preparedAutosave: prep) } catch {
                fac.present(error, title: "Autosave Failed", for: session)
            }
        }
        registry[id].autosaveTask = .init(token: token, task: task)
    }

    func cancelAutosave(for session: DocumentSession) {
        let home = KeyWindowRouter.shared.home(for: registry) ?? self
        if home.shownSession === session || shownSession === session {
            registry.autosaveTask?.cancel(); registry.autosaveTask = nil
        }
        cancelBackgroundAutosave(for: session)
    }

    func cancelBackgroundAutosave(for session: DocumentSession) {
        registry[session].autosaveTask?.task.cancel(); registry[session].autosaveTask = nil
    }

    func canAutosave(session: DocumentSession) -> Bool {
        guard !hasWorkspaceMutationRecoveryLoadFailure, let url = sessionStateURL(for: session),
              registry.isShownByAnyWindow(session) || registry.isWarmSession(session, at: url)
              || isRetiredEditorSession(session) else { return false }
        return saveBlockingError(for: session, at: url, requiresWriteAuthority: false) == nil
            && !isSaveBlockedByWindowPrompt(at: url)
    }

    func isSaveBlockedByWindowPrompt(at url: URL) -> Bool {
        registry.connectedWindows.contains { $0.saveBlockingPromptURLs.contains { $0.matchesPath(url) } }
    }
}
