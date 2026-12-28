import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct SaveCopyRequest {
    let session: DocumentSession, text: String, oldURL: URL, location: FSLocation
    let retirement: RetiredEditorDocumentSession?
}

@MainActor
extension AppState {
    var missingFileHasEditsBeyondLastDiskText: Bool {
        windowState.missingFilePrompt.map { !isUneditedSinceCleanDetach(shownSession, at: $0.fileURL) } ?? false
    }

    func saveMissingFileCopy() {
        guard let prompt = windowState.missingFilePrompt else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = prompt.fileURL.lastPathComponent
        panel.directoryURL = prompt.fileURL.deletingLastPathComponent()
        panel.allowedContentTypes = Self.supportedContentTypes
        guard panel.runModal() == .OK, let url = panel.url else { return }
        presentError(title: "Could Not Save Copy") { try saveDetachedCurrentDocument(to: url) }
    }

    func closeMissingFile() {
        guard let prompt = windowState.missingFilePrompt else { return }
        guard presentError(title: "Could Not Close File", {
            try validateWorkspaceMutationRecoveryStoresLoaded(at: prompt.fileURL)
        }) else { return }
        let key = prompt.fileURL
        guard let currentStateURL = sessionStateURL(for: shownSession), currentStateURL.matchesPath(key) else {
            windowState.missingFilePrompt = nil; return
        }
        let closing = shownSession
        if let indeterminate = registry[closing].indeterminateWrite {
            let url = registry[closing].indeterminateWriteContext?.location.fileURL ?? prompt.fileURL
            present(
                MarkdownFileStoreError.writeRequiresReconciliation(url, indeterminate),
                title: "Could Not Close File"
            )
            return
        }
        guard clearWorkspaceMutationTextRecovery(for: closing) else { return }
        discardRetiredEditorDocumentSession(closing, canonicalURL: key)
        clearSessionState(for: closing, fallbackURL: key); cancelPendingEditorNavigationIfNeeded()
        if var tree = workspaceTree, tree.selectedNode != nil { tree.selectNode(id: nil); workspaceTree = tree }
        let empty = DocumentSession(); shownSession = empty
        retainUnanchoredManagedSessionOwnership(for: empty); refreshWorkspaceWatcherEventFilter()
        observeCurrentDocument(); scheduleCompletionWorkspaceRefresh()
        notifyEditorFindDocumentDidSwitch(); promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func restoreRecoveryPrompt(for session: DocumentSession) {
        let windows = registry.connectedWindows.filter { $0.shownSession === session }
        guard !windows.isEmpty else { return }
        func clearAll() {
            for win in windows {
                win.clearAllFilePrompts(); win.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
        let rec = registry[session]
        if rec.mutationRecoveryID != nil { clearAll(); refreshWorkspaceMutationReconciliationPrompt(); return }
        refreshWorkspaceMutationReconciliationPrompt()
        guard let stateURL = sessionStateURL(for: session) else { clearAll(); return }
        let urlRec = registry[stateURL]
        if rec.indeterminateWrite != nil {
            refreshIndeterminateFileWriteReconciliation(for: session)
        } else if urlRec.isDetached {
            clearAll(); for win in windows {
                win.missingFilePrompt = .init(fileURL: stateURL)
            }
        } else if urlRec.pendingExternalText != nil || urlRec.pendingExternalFileVersion != nil {
            clearAll(); for win in windows {
                win.externalChangePrompt = .init(fileURL: stateURL)
            }
            resolveDeferredExternalChangeIfPossible(for: session)
        } else { clearAll() }
    }

    func clearPromptsNotMatchingCurrentDocument() {
        refreshWorkspaceMutationReconciliationPrompt()
        guard let url = sessionStateURL(for: shownSession) else {
            windowState.clearAllFilePrompts(); windowState.indeterminateFileWriteReconciliationPrompt = nil; return
        }
        windowState.clearFilePrompts { !$0.matchesPath(url) }
        if let prompt = windowState.indeterminateFileWriteReconciliationPrompt, !prompt.fileURL.matchesPath(url) {
            windowState.indeterminateFileWriteReconciliationPrompt = nil
        }
    }

    func saveDetachedCurrentDocument(to destinationURL: URL) throws {
        guard let oldURL = windowState.missingFilePrompt?.fileURL,
              let curURL = sessionStateURL(for: shownSession), curURL.matchesPath(oldURL)
        else { return }
        try saveShownSessionCopy(from: oldURL, to: destinationURL)
    }

    func saveShownSessionCopy(from oldURL: URL, to destinationURL: URL) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: oldURL)
        let session = shownSession
        guard !isExternalSourceMutationFenced(for: session), registry[session].externalDiskInspectionTask == nil else {
            throw AppStateError.unresolvedExternalChange(oldURL)
        }
        guard !hasPendingEditorSource(for: session) else { throw AppStateError.pendingEditorSource(oldURL) }
        let retirement = try validatedRetirementForSaveCopy(session: session, oldURL: oldURL)
        let text = session.text
        let loc = try workspaceSaveCopyLocation(for: destinationURL, session: session)
        let dest = loc.fileURL
        if let existing = registry.warmSession(at: dest), existing !== session {
            throw AppStateError.invalidSessionIdentity(dest)
        }
        let insp = try validateWorkspaceSaveCopyDestinationOwnership(at: loc, excluding: session)
        if let rec = registry[session].textRecoveryContext,
           workspaceSaveCopyFileURLsMayAlias(rec.originalURL, dest, parentIsCaseSensitive: insp.parentIsCaseSensitive)
        { throw AppStateError.recoveryDestinationConflictsOriginal(dest) }
        let destAuth = try prepareEditorImageAssetDocumentDestinationAuthority(at: loc)
        let exp = try workspaceSaveCopyExpectation(for: session, at: loc, initialInspection: insp)
        try destAuth.validateParentNamespaceBinding()
        let outcome = try performAnchoredFileSave(text: text, at: loc, expecting: exp)
        let req = SaveCopyRequest(session: session, text: text, oldURL: oldURL, location: loc, retirement: retirement)
        try finishShownSessionCopySave(outcome, request: req, destinationAuthority: destAuth)
    }

    private func finishShownSessionCopySave(
        _ outcome: WorkspaceFileWriteOutcome, request: SaveCopyRequest,
        destinationAuthority: PreparedImageAssetDestinationAuthority
    ) throws {
        let dest = request.location.fileURL
        switch outcome {
        case let .committedAndDurable(result):
            let imgAuth: PreparedEditorImageAssetDocumentAuthority
            do { imgAuth = try destinationAuthority.bindWrittenDocument(expectedIdentity: result.metadata.identity)
            } catch {
                let ind = WorkspaceIndeterminateFileWrite(
                    reason: (error as? WorkspaceAnchoredFileSystemError) ?? .namespaceChanged,
                    preparedMetadata: result.metadata, recoveryArtifact: result.cleanupState
                )
                retainCommittedFileWriteCleanupNotice(result, destinationURL: dest)
                quarantineIndeterminateSaveCopy(request, result: ind)
                throw MarkdownFileStoreError.writeRequiresReconciliation(dest, ind)
            }
            let digest = result.sha256Digest ?? WorkspaceSearchContentFingerprint(text: request.text).sha256Digest
            let binding = AnchoredWorkspaceSessionFileBinding(
                location: request.location, identity: result.metadata.identity, sha256Digest: digest
            )
            completeDetachedSaveCopy(
                request, binding: binding, imageAuthority: imgAuth,
                cleanupResult: result.cleanupState == .none ? nil : result
            )
        case let .notCommitted(result): throw notCommittedFileWriteError(result, destinationURL: dest)
        case let .committedButIndeterminate(result):
            quarantineIndeterminateSaveCopy(request, result: result)
            throw MarkdownFileStoreError.writeRequiresReconciliation(dest, result)
        }
    }

    func refreshIndeterminateFileWriteReconciliation() {
        refreshIndeterminateFileWriteReconciliation(for: shownSession)
    }

    private func completeDetachedSaveCopy(
        _ req: SaveCopyRequest, binding: AnchoredWorkspaceSessionFileBinding,
        imageAuthority: PreparedEditorImageAssetDocumentAuthority, cleanupResult: WorkspaceDurableFileWrite?
    ) {
        let dest = binding.location.fileURL
        clearSessionState(for: req.session, fallbackURL: req.oldURL, removesEditorBindingRegistration: false)
        rehomeRetirement(req.retirement, session: req.session, from: req.oldURL, to: dest)
        _ = advanceSessionLifecycle(for: req.session)
        req.session.markSaved(text: req.text, url: dest); _ = clearWorkspaceMutationTextRecovery(for: req.session)
        registry.setWarmSession(req.session, at: dest)
        adoptAnchoredFileBinding(
            binding, for: req.session, preparedImageAssetAuthority: imageAuthority,
            allowsImageAssetAuthorityBootstrap: true
        )
        registry[dest].lastKnownDiskHash = Self.contentHash(req.text); registry[dest]
            .lastKnownDiskModificationDate = nil
        handleSessionAccess(url: dest,
                            isDirty: false); notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: req.session)
        rememberRecentItem(dest); restoreRecoveryPrompt(for: req.session)
        finishRetiredEditorDocumentSessionIfPossible(for: req.session)
        if let cleanupResult { presentCommittedFileWriteCleanup(cleanupResult, destinationURL: dest) }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    private func validatedRetirementForSaveCopy(
        session: DocumentSession, oldURL: URL
    ) throws -> RetiredEditorDocumentSession? {
        let ret = registry[oldURL].retiredSession
        if let ret {
            guard ret.canonicalURL == oldURL, ret.session === session else {
                throw AppStateError.duplicateSessionOwnership(oldURL)
            }
            let live = liveEditorDocumentBindingInstallations(for: session)
            guard ret.awaitingInstallations == live, live.allSatisfy({
                ret.bindingIDs.contains($0.bindingID) && registry.editorBindingInstallations[$0] === session
                    && registry.editorDocumentBindingSessions[$0.bindingID] === session
            }) else { throw AppStateError.invalidSessionIdentity(oldURL) }
        }
        if registry.table.urls
            .contains(where: { !$0.key.matchesPath(oldURL) && $0.value.retiredSession?.session === session })
        {
            throw AppStateError.duplicateSessionOwnership(oldURL)
        }
        return ret
    }

    private func rehomeRetirement(
        _ ret: RetiredEditorDocumentSession?, session: DocumentSession, from oldURL: URL, to dest: URL
    ) {
        guard let ret else { return }
        registry[oldURL].retiredSession = nil
        registry[dest].retiredSession = .init(
            canonicalURL: dest, session: session, bindingIDs: ret.bindingIDs,
            awaitingInstallations: ret.awaitingInstallations,
            securityScopedAuthorityOwners: ret.securityScopedAuthorityOwners
        )
    }

    private func workspaceSaveCopyExpectation(
        for session: DocumentSession, at location: FSLocation,
        initialInspection: WorkspaceNoFollowFileTargetInspection?
    ) throws -> WorkspaceNoFollowFileWriteExpectation {
        let rec = registry[session]
        if let ind = rec.indeterminateWrite {
            guard rec.indeterminateWriteContext?.location == location, case .missing = initialInspection?.state else {
                throw MarkdownFileStoreError.writeRequiresReconciliation(location.fileURL, ind)
            }
            return .missing
        }
        guard let initialInspection else { throw WorkspaceAnchoredFileSystemError.unreadable }
        switch initialInspection.state {
        case let .regular(id): return .existing(id)
        case .missing: return .missing
        }
    }

    private func quarantineIndeterminateSaveCopy(_ req: SaveCopyRequest, result: WorkspaceIndeterminateFileWrite) {
        let ctx = IndeterminateSessionWriteContext(
            location: req.location, preparedSHA256Digest: WorkspaceSearchContentFingerprint(text: req.text).sha256Digest
        )
        let id = ObjectIdentifier(req.session); let dest = ctx.location.fileURL
        clearSessionState(for: req.session, fallbackURL: req.oldURL, removesEditorBindingRegistration: false)
        rehomeRetirement(req.retirement, session: req.session, from: req.oldURL, to: dest)
        _ = advanceSessionLifecycle(for: req.session)
        registry.setIndeterminateWrite(result, for: id); registry[id].indeterminateWriteContext = ctx
        registry.setWarmSession(req.session, at: dest)
        req.session.reset(text: req.text, url: dest, fileKind: req.session.fileKind, isDirty: true)
        handleSessionAccess(url: dest,
                            isDirty: true); notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: req.session)
        cancelAutosave(for: req.session); refreshIndeterminateFileWriteReconciliation(for: req.session)
    }

    private func workspaceSaveCopyLocation(for destinationURL: URL, session: DocumentSession) throws -> FSLocation {
        let rec = registry[session]
        if let ind = rec.indeterminateWrite {
            guard let ctx = rec.indeterminateWriteContext, destinationURL.matchesPath(ctx.location.fileURL),
                  WorkspaceNoFollowFileInspector.status(at: ctx.location) == .missing
            else {
                refreshIndeterminateFileWriteReconciliation(for: session)
                throw MarkdownFileStoreError.writeRequiresReconciliation(
                    rec.indeterminateWriteContext?.location.fileURL ?? destinationURL, ind
                )
            }
            return ctx.location
        }
        guard let workspaceRootURL else { return try FSLocation(fileURL: destinationURL) }
        if let auth = workspaceRootContext.workspaceSearchRootAuthority,
           let rel = try? auth.relativePath(forFileURL: destinationURL)
        {
            guard workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
            else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
            return try auth.location(relativePath: rel)
        }
        guard !Self.isDescendant(destinationURL, of: workspaceRootURL) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        do { return try FSLocation(fileURL: destinationURL) } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
}
