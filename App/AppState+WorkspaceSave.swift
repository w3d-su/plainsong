import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ManagedSessionWriteContext {
    let location: FSLocation, expectedIdentity: WorkspaceFileSystemIdentity
    let expectation: WorkspaceNoFollowFileWriteExpectation
}

@MainActor
struct PreparedAutosave {
    private let sessionIdentity: ObjectIdentifier, version: Int, content: WorkspacePreparedMarkdownSave

    static func prepare(for session: DocumentSession) async -> Self? {
        let text = session.text; guard session.isDirty, text.utf8.count >= 512 * 1024 else { return nil }
        let (saved, version) = (session.savedText, session.version)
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

@MainActor
extension AppState {
    func saveBlockingError(
        for session: DocumentSession, at url: URL, requiresWriteAuthority: Bool, includesSaveAsPanel: Bool = true
    ) -> Error? {
        let rec = registry[session]
        if rec.hasMutationWriteFence || rec.hasIndeterminateMutation || (includesSaveAsPanel && rec.isSaveAsPanelOpen) {
            return AppStateError.workspaceMutationInProgress(url)
        }
        if hasPendingEditorSource(for: session) { return AppStateError.pendingEditorSource(url) }
        if let ind = rec.indeterminateWrite {
            return MarkdownFileStoreError.writeRequiresReconciliation(
                rec.indeterminateWriteContext?.location.fileURL ?? url,
                ind
            )
        }
        if isDetachedFromMissingFile(at: url) { return AppStateError.missingFile(url) }
        if requiresWriteAuthority, managedSessionWriteContext(for: session) == nil {
            return AppStateError.invalidSessionIdentity(url)
        }
        let urlRec = registry[url]
        let hasExternalPrompt = registry.connectedWindows
            .contains { $0.externalChangePrompt?.fileURL.matchesPath(url) == true }
        if urlRec.pendingExternalText != nil || urlRec.pendingExternalFileVersion != nil || hasExternalPrompt
            || rec.externalReloadTask != nil || rec.pendingExternalReloadApplication != nil
            || urlRec.deferredExternalResolution != nil || rec.externalDiskInspectionTask != nil
        { return AppStateError.unresolvedExternalChange(url) }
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
        let text = session.text
        if hasConflictingPhysicalSessionOwnership(ctx.expectedIdentity, excluding: session) {
            throw AppStateError.duplicateSessionOwnership(url)
        }
        let outcome = try performAnchoredFileSave(
            text: text, at: ctx.location, expecting: ctx.expectation, prepared: preparedAutosave?.content(for: session)
        )
        try finishSave(outcome, text: text, session: session, context: ctx)
    }

    private func finishSave(
        _ outcome: WorkspaceFileWriteOutcome, text: String, session: DocumentSession,
        context ctx: ManagedSessionWriteContext
    ) throws {
        let (id, dest) = (ObjectIdentifier(session), ctx.location.fileURL)
        let cleanupResult: WorkspaceDurableFileWrite?; let textDigest: String
        switch outcome {
        case let .committedAndDurable(result):
            textDigest = result.sha256Digest ?? Self.contentHash(text)
            cleanupResult = result.cleanupState == .none ? nil : result
            registry.setIndeterminateWrite(nil, for: id); registry[id].indeterminateWriteContext = nil
            let imgAuth = rebindEditorImageAssetDocumentAuthorityAfterSave(
                for: session, location: ctx.location, replacing: ctx.expectedIdentity, with: result.metadata.identity
            )
            adoptAnchoredFileBinding(
                .init(location: ctx.location, identity: result.metadata.identity, sha256Digest: textDigest),
                for: session, preparedImageAssetAuthority: imgAuth
            )
        case let .notCommitted(result):
            if result.reason == .changedIdentity || result
                .reason == .changedContent { handleExternalChange(for: session) }
            throw notCommittedFileWriteError(result, destinationURL: dest)
        case let .committedButIndeterminate(result):
            registry.setIndeterminateWrite(result, for: id)
            registry[id].indeterminateWriteContext = .init(
                location: ctx.location,
                preparedSHA256Digest: Self.contentHash(text)
            )
            cancelAutosave(for: session); refreshIndeterminateFileWriteReconciliation(for: session)
            throw MarkdownFileStoreError.writeRequiresReconciliation(dest, result)
        }
        session.markSaved(text: text, url: dest); _ = clearWorkspaceMutationTextRecovery(for: session)
        registry.sessionPolicy.updateDirtyState(for: dest, isDirty: false); registry.setDetached(false, for: dest)
        registry[dest].lastKnownDiskHash = textDigest; registry[dest].lastKnownDiskModificationDate = nil
        if let cleanupResult { presentCommittedFileWriteCleanup(cleanupResult, destinationURL: dest) }
    }

    private func managedSessionWriteContext(for session: DocumentSession) -> ManagedSessionWriteContext? {
        if let binding = anchoredSessionFileBinding(for: session) {
            return .init(
                location: binding.location, expectedIdentity: binding.identity,
                expectation: .existingContent(binding.identity, sha256Digest: binding.sha256Digest)
            )
        }
        if case let .proven(proof)? = registry[session].unanchoredOwnershipProof {
            return .init(
                location: proof.location, expectedIdentity: proof.identity,
                expectation: .existingContent(proof.identity, sha256Digest: proof.sha256Digest)
            )
        }
        return nil
    }

    private func isDetachedFromMissingFile(at url: URL) -> Bool {
        registry[url].isDetached || registry.connectedWindows
            .contains { $0.missingFilePrompt?.fileURL.matchesPath(url) == true }
    }

    func performAnchoredFileSave(
        text: String, at location: FSLocation, expecting exp: WorkspaceNoFollowFileWriteExpectation,
        prepared: WorkspacePreparedMarkdownSave? = nil
    ) throws -> WorkspaceFileWriteOutcome {
        if let override = registry.anchoredFileSaveOverride { return try override(text, location, exp) }
        if let prepared { return try registry.fileStore.save(prepared, at: location, expecting: exp) }
        return try registry.fileStore.save(text: text, at: location, expecting: exp)
    }

    func notCommittedFileWriteError(_ result: WorkspaceNotCommittedFileWrite,
                                    destinationURL: URL) -> MarkdownFileStoreError
    {
        if result.artifactState != .none {
            retainFileWriteArtifactNotice(
                destinationURL: destinationURL,
                destinationWasCommitted: false,
                artifactState: result.artifactState
            )
        }
        return .notCommitted(result, destinationURL: destinationURL)
    }

    func presentCommittedFileWriteCleanup(_ result: WorkspaceDurableFileWrite, destinationURL: URL) {
        guard result.cleanupState != .none else { return }
        retainCommittedFileWriteCleanupNotice(result, destinationURL: destinationURL)
        present(
            MarkdownFileStoreError.committedWithCleanupRequired(destinationURL, result),
            title: "File Saved; Cleanup Required"
        )
    }

    func retainCommittedFileWriteCleanupNotice(_ result: WorkspaceDurableFileWrite, destinationURL: URL) {
        guard result.cleanupState != .none else { return }
        retainFileWriteArtifactNotice(
            destinationURL: destinationURL,
            destinationWasCommitted: true,
            artifactState: result.cleanupState
        )
    }

    private func retainFileWriteArtifactNotice(
        destinationURL: URL, destinationWasCommitted: Bool, artifactState: WorkspaceFileWriteArtifactState
    ) {
        guard artifactState != .none else { return }
        let notice = FileWriteArtifactNotice(
            destinationURL: destinationURL.standardizedFileURL,
            destinationWasCommitted: destinationWasCommitted, artifactState: artifactState
        )
        guard !registry.fileWriteArtifactNotices.contains(notice) else { return }
        registry.fileWriteArtifactNotices.append(notice); KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
    }

    func acknowledgeFileWriteArtifactNotice(id: FileWriteArtifactNotice.ID) {
        registry.fileWriteArtifactNotices.removeAll { $0.id == id }; KeyWindowRouter.shared.forgetNotice(id)
    }

    func moveCurrentDocumentWorkToBackgroundBeforeSwitch() {
        moveCurrentAutosaveToBackground(for: shownSession)
    }

    // MARK: - Autosave

    @discardableResult
    func flushAutosaveIfNeeded() -> Set<ObjectIdentifier> {
        let sessions = registry.sessions(from: [.windowDocuments, .warmCache, .retired]).sorted {
            ($0.fileURL?.absoluteString ?? "").utf8.lexicographicallyPrecedes(($1.fileURL?.absoluteString ?? "").utf8)
        }
        var failed: Set<ObjectIdentifier> = []
        for session in sessions where session.isDirty && canAutosave(session: session) {
            do { try save(session: session) } catch {
                failed.insert(ObjectIdentifier(session)); present(error, title: "Could Not Save Changes", for: session)
            }
        }
        return failed
    }

    func scheduleAutosave() {
        let session = shownSession
        guard KeyWindowRouter.shared.isHome(self) else { scheduleBackgroundAutosave(for: session); return }
        cancelBackgroundAutosave(for: session); registry.autosaveTask?.cancel()
        guard canAutosave(session: session) else { return }
        let delay = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        registry.autosaveTask = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard !Task.isCancelled, let self, let session, shownSession === session else { return }
            let prepared = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, shownSession === session else { return }
            registry.autosaveTask = nil
            guard session.isDirty, canAutosave(session: session) else { return }
            presentError(title: "Autosave Failed") { try save(session: session, preparedAutosave: prepared) }
        }
    }

    func scheduleAutosave(for session: DocumentSession) {
        guard session === shownSession, KeyWindowRouter.shared.isHome(self) else {
            scheduleBackgroundAutosave(for: session); return
        }
        scheduleAutosave()
    }

    func moveCurrentAutosaveToBackground(for session: DocumentSession) {
        guard session === shownSession else { return }
        guard KeyWindowRouter.shared.isHome(self) else {
            if session.isDirty, registry[session].autosaveTask == nil { scheduleBackgroundAutosave(for: session) }
            return
        }
        let reschedule = registry.autosaveTask != nil && session.isDirty
        registry.autosaveTask?.cancel(); registry.autosaveTask = nil
        if reschedule { scheduleBackgroundAutosave(for: session) }
    }

    private func scheduleBackgroundAutosave(for session: DocumentSession) {
        cancelBackgroundAutosave(for: session)
        guard session.isDirty, canAutosave(session: session) else { return }
        let (id, token, delay) = (
            ObjectIdentifier(session),
            UUID(),
            UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        )
        let task = Task { @MainActor [weak self, registry, weak session] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let session, !Task.isCancelled, registry[id].autosaveTask?.token == token else { return }
            let prepared = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, registry[id].autosaveTask?.token == token else { return }
            registry[id].autosaveTask = nil
            let facade = self ?? KeyWindowRouter.shared.home(for: registry) ?? KeyWindowRouter.shared
                .closedOwner(for: registry)
                ?? WorkspaceSceneReopener.shared.knownOwner.flatMap { $0.registry === registry ? $0 : nil }
            guard let facade, session.isDirty, facade.canAutosave(session: session) else { return }
            do { try facade.save(session: session, preparedAutosave: prepared) } catch {
                facade.present(error, title: "Autosave Failed", for: session)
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
              registry.isShownByAnyWindow(session) || registry
                  .isWarmSession(session, at: url) || isRetiredEditorSession(session)
        else { return false }
        return saveBlockingError(for: session, at: url, requiresWriteAuthority: false) == nil
            && !isSaveBlockedByWindowPrompt(at: url)
    }

    func isSaveBlockedByWindowPrompt(at url: URL) -> Bool {
        registry.connectedWindows.contains { $0.saveBlockingPromptURLs.contains { $0.matchesPath(url) } }
    }
}
