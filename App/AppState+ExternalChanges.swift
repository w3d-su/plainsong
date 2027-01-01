import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    /// Delays before each re-read of a transient outcome (M2). A read that lands while
    /// another tool replaces the file (an atomic save, `git`, a sync client) sees it change
    /// identity, change size or briefly become unreadable; looking again for about 1.7 s
    /// before detaching keeps a clean document from turning into a Reload/Keep Mine conflict.
    static let externalInspectionTransientRetryDelays: [UInt64] = [200_000_000, 500_000_000, 1_000_000_000]

    func isExternalSourceMutationFenced(for session: DocumentSession) -> Bool {
        let id = ObjectIdentifier(session)
        if registry.table[session: id].externalReloadTask != nil || registry.table[session: id]
            .pendingExternalReloadApplication != nil { return true }
        return sessionStateURL(for: session).map { registry.table[url: $0].deferredExternalResolution != nil } ?? false
    }

    func canPublishEditorSourceDuringExternalResolution(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession
    ) -> Bool {
        guard isExternalSourceMutationFenced(for: session) else { return true }
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].externalReloadTask == nil,
              registry.table[session: id].pendingExternalReloadApplication == nil else { return false }
        return registry.pendingEditorSourceInstallations[installation] === session
    }

    func reloadExternallyChangedFile() {
        beginExternalChangeChoice(.reload)
    }

    func keepMineForExternallyChangedFile() {
        beginExternalChangeChoice(.keepMine)
    }

    private func beginExternalChangeChoice(_ intent: DeferredExternalChangeResolution) {
        guard let prompt = windowState.externalChangePrompt else { return }
        let key = prompt.fileURL
        let session = shownSession
        guard let stateURL = sessionStateURL(for: session),
              exactFileURLSpellingMatches(stateURL, key),
              registry.table[url: key].pendingExternalText != nil || registry.table[url: key]
                  .pendingExternalFileVersion != nil
        else {
            windowState.externalChangePrompt = nil
            return
        }

        registry.cancelExternalDiskInspectionTask(for: ObjectIdentifier(session))
        registry.setDeferredExternalResolution(intent, for: key)
        registry.table[url: key].externalResolutionIntentCapture = ExternalResolutionIntentCapture(
            intent: intent,
            sourceSnapshot: EditorDocumentSourceSnapshot(source: session.text, revision: session.version),
            diskEventGeneration: currentExternalDiskEventGeneration(for: session)
        )
        cancelAutosave(for: session)
        if intent == .keepMine { supersedeExternalResolutionRead(for: session) }
        guard !hasPendingEditorSource(for: session) else { return }
        if intent == .reload { supersedeExternalResolutionRead(for: session) }
        startExternalResolutionRead(for: session, canonicalURL: key, intent: intent)
    }

    func resolveDeferredExternalChangeIfPossible(for session: DocumentSession) {
        restartExternalResolutionIfNeeded(for: session)
    }

    func restartExternalResolutionIfNeeded(for session: DocumentSession) {
        guard !hasPendingEditorSource(for: session),
              let url = sessionStateURL(for: session),
              let intent = registry.table[url: url].deferredExternalResolution,
              isAddressableExternalResolutionSession(session, canonicalURL: url)
        else { return }
        startExternalResolutionRead(for: session, canonicalURL: url, intent: intent)
    }

    func synchronizePendingExternalReloadIfPossible(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard var application = registry.table[session: id].pendingExternalReloadApplication,
              application.session === session,
              let operation = registry.table[session: id].externalReloadTask,
              operation.token == application.token, operation.generation == application.generation,
              session.version == application.acceptedSourceSnapshot.revision
        else {
            if registry.table[session: id].pendingExternalReloadApplication?.session === session {
                abortExternalResolutionAfterUnexpectedSourceChange(for: session)
            }
            return
        }
        let live = liveEditorDocumentBindingInstallations(for: session)
        application.synchronizedInstallations.formIntersection(live)
        for installation in live where !application.synchronizedInstallations.contains(installation) {
            if registry.editorBindingInstallations[installation] === session,
               let sync = registry.editorDocumentSourceSynchronizers[installation],
               sync(application.acceptedSourceSnapshot)
            { application.synchronizedInstallations.insert(installation) }
        }
        registry.setPendingExternalReloadApplication(application, for: id)
        guard liveEditorDocumentBindingInstallations(for: session).isSubset(of: application.synchronizedInstallations)
        else { return }
        finalizeExternalResolution(application)
    }

    func handleCurrentDocumentExternalChange(fileID: StaticString = #fileID, line: UInt = #line) {
        handleExternalChange(for: shownSession, fileID: fileID, line: line)
    }

    /// Internal, not private, so the B2 registry tests can show it accepts a session that only a
    /// second window shows (`docs/window-state-gates.md` §2.3).
    func isAddressableExternalResolutionSession(_ session: DocumentSession, canonicalURL: URL) -> Bool {
        guard let stateURL = sessionStateURL(for: session),
              exactFileURLSpellingMatches(stateURL, canonicalURL) else { return false }
        return registry.contains(session, in: [
            .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations,
        ])
    }

    func handleExternalChange(
        for session: DocumentSession, advancingDiskEvent: Bool = true,
        fileID: StaticString = #fileID, line: UInt = #line
    ) {
        traceExternalChange(for: session, advancingDiskEvent: advancingDiskEvent, fileID: fileID, line: line)
        let id = ObjectIdentifier(session)
        guard !registry.table[session: id].hasMutationWriteFence,
              !registry.table[session: id].hasIndeterminateMutation else { return }
        if registry.table[session: id]
            .indeterminateWrite != nil
        {
            refreshIndeterminateFileWriteReconciliation(for: session)
            return
        }
        guard let stateURL = sessionStateURL(for: session) else { return }
        guard let location = retainedManagedSessionLocation(for: session),
              exactFileURLSpellingMatches(location.fileURL, stateURL)
        else {
            if !FileManager.default.fileExists(atPath: stateURL.path(percentEncoded: false)) {
                markSessionDetachedFromMissingFile(session, url: stateURL)
            }
            return
        }
        let diskGen = advancingDiskEvent
            ? advanceExternalDiskEventGeneration(for: session) : currentExternalDiskEventGeneration(for: session)
        registry.cancelExternalDiskInspectionTask(for: id)
        if let intent = registry.table[url: stateURL].deferredExternalResolution {
            guard refreshExternalResolutionIntentCapture(
                for: session, canonicalURL: stateURL, intent: intent, diskEventGeneration: diskGen
            ) else { return }
            restartExternalResolutionIfNeeded(for: session)
            if session === shownSession { restoreRecoveryPrompt(for: session) }
            return
        }
        startExternalDiskInspection(
            for: session,
            canonicalURL: stateURL,
            location: location,
            diskEventGeneration: diskGen
        )
    }

    func startExternalDiskInspection(
        for session: DocumentSession, canonicalURL stateURL: URL, location: WorkspaceFileSystemLocation,
        diskEventGeneration: UInt64, transientRetry: Int = 0
    ) {
        let id = ObjectIdentifier(session)
        let token = UUID()
        let lifecycle = currentSessionLifecycleGeneration(for: session)
        let snapshot = EditorDocumentSourceSnapshot(source: session.text, revision: session.version)
        let reader = registry.coherentFileReader
        let preparer = registry.externalReloadApplicationPreparer
        let ctx = ExternalDiskInspectionReadContext(
            canonicalURL: stateURL, location: location, token: token,
            lifecycleGeneration: lifecycle, diskEventGeneration: diskEventGeneration, transientRetry: transientRetry
        )
        let delay = transientRetry > 0 ? Self.externalInspectionTransientRetryDelays[transientRetry - 1] : 0
        let task = Task { @MainActor [weak self, weak session] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }
            }
            let prepared = await prepareExternalFileRead(
                at: location, reader: reader, applicationPreparer: preparer, sourceSnapshot: snapshot
            )
            guard !Task.isCancelled, let self, let session else { return }
            completeExternalDiskInspection(prepared, session: session, context: ctx)
        }
        registry.setExternalDiskInspectionTask(ExternalDiskInspectionTask(
            token: token, session: session, canonicalURL: stateURL, location: location,
            lifecycleGeneration: lifecycle, diskEventGeneration: diskEventGeneration,
            sourceSnapshot: snapshot, task: task, transientRetry: transientRetry
        ), for: id)
    }

    /// Whether `session` was detached from `url` while clean and has not changed since (M2).
    /// It holds no edits a reload could lose, so when the file reads back it reloads like a
    /// clean document. It stays marked dirty while detached because the editor copy is then
    /// the only copy.
    func isUneditedSinceCleanDetach(_ session: DocumentSession, at url: URL) -> Bool {
        guard let record = registry.table[session: ObjectIdentifier(session)].cleanDetachedRecord else { return false }
        return record.revision == session.version
            && exactFileURLSpellingMatches(record.stateURL, url)
            && !hasPendingEditorSource(for: session)
    }

    /// Outcomes a read can see while another tool is replacing the file. A missing file is
    /// not one of them: it detaches at once so a deletion is reported promptly.
    static func isTransientExternalReadOutcome(_ outcome: WorkspaceCoherentFileReadOutcome) -> Bool {
        switch outcome {
        case .namespaceChanged, .unstable, .unreadable: true
        case .loaded, .missing, .symbolicLink, .notRegularFile, .invalidUTF8, .cancelled: false
        }
    }

    func recordKnownDiskText(_ text: String, for url: URL, modificationDate: Date? = nil) {
        registry.table[url: url].lastKnownDiskHash = Self.contentHash(text)
        registry.table[url: url].lastKnownDiskModificationDate = modificationDate ?? Self
            .contentModificationDate(for: url)
    }

    func clearSessionState(
        for session: DocumentSession, fallbackURL: URL? = nil, removesEditorBindingRegistration: Bool = true
    ) {
        let id = ObjectIdentifier(session)
        var keys = Set(registry.warmSessionURLs(for: session))
        if let url = sessionStateURL(for: session) { keys.insert(url) }
        if let fallbackURL { keys.insert(fallbackURL) }
        registry.cancelExternalDiskInspectionTask(for: id)
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
        cancelAutosave(for: session)
        if removesEditorBindingRegistration { removeEditorDocumentBindingRegistration(for: session) }
        registry.table[session: id].anchoredFileBinding = nil
        registry.table[session: id].unanchoredOwnershipProof = nil
        registry.table[session: id].cleanDetachedRecord = nil
        discardEditorImageAssetDocumentAuthority(for: session)
        registry.setIndeterminateWrite(nil, for: id)
        registry.table[session: id].indeterminateWriteContext = nil
        registry.table[session: id].externalDiskEventGeneration = 0
        for key in keys {
            clearURLKeyedSessionState(at: key, removing: session)
        }
    }

    private func clearURLKeyedSessionState(at key: URL, removing session: DocumentSession) {
        registry.removeWarmSession(session, at: key)
        guard !workspaceMutationManagedSessions().contains(where: { candidate in
            candidate !== session && sessionStateURL(for: candidate)
                .map { exactFileURLSpellingMatches($0, key) } == true
        }) else { return }
        registry.sessionPolicy.remove(key)
        registry.table[url: key].lastKnownDiskHash = nil
        registry.table[url: key].lastKnownDiskModificationDate = nil
        clearExternalChangeConflict(at: key)
        registry.setDeferredExternalResolution(nil, for: key)
        registry.table[url: key].externalResolutionIntentCapture = nil
        registry.setDetached(false, for: key)
        for window in allPromptWindows() {
            if window.externalChangePrompt.map({ exactFileURLSpellingMatches($0.fileURL, key) }) == true {
                window.externalChangePrompt = nil
            }
            if window.missingFilePrompt.map({ exactFileURLSpellingMatches($0.fileURL, key) }) == true {
                window.missingFilePrompt = nil
            }
            if window.indeterminateFileWriteReconciliationPrompt
                .map({ exactFileURLSpellingMatches($0.fileURL, key) }) == true
            {
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
    }

    func markSessionDetachedFromMissingFile(_ session: DocumentSession, url: URL) {
        let id = ObjectIdentifier(session)
        registry.cancelExternalDiskInspectionTask(for: id)
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
        registry.setDetached(true, for: url)
        clearExternalChangeConflict(at: url)
        registry.setDeferredExternalResolution(nil, for: url)
        registry.table[url: url].externalResolutionIntentCapture = nil
        registry.table[url: url].lastKnownDiskHash = nil
        registry.table[url: url].lastKnownDiskModificationDate = nil
        registry.sessionPolicy.updateDirtyState(for: url, isDirty: true)
        cancelAutosave(for: session)
        if !session.isDirty {
            session.reset(text: session.text, url: session.fileURL, fileKind: session.fileKind, isDirty: true)
            registry.table[session: id].cleanDetachedRecord = CleanDetachedSessionRecord(
                stateURL: url,
                revision: session.version
            )
        } else if !isUneditedSinceCleanDetach(session, at: url) {
            registry.table[session: id].cleanDetachedRecord = nil
        }
        restoreRecoveryPrompt(for: session)
    }

    nonisolated static func contentHash(_ text: String) -> String {
        WorkspaceSearchContentFingerprint(text: text).sha256Digest
    }

    static func contentModificationDate(for url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    static func modificationDate(from metadata: WorkspaceCoherentFileMetadata) -> Date {
        Date(timeIntervalSince1970: Double(metadata.modificationSeconds) + Double(metadata.modificationNanoseconds) /
            1_000_000_000)
    }

    func currentExternalDiskEventGeneration(for session: DocumentSession) -> UInt64 {
        registry.table[session: ObjectIdentifier(session)].externalDiskEventGeneration
    }

    @discardableResult
    func advanceExternalDiskEventGeneration(for session: DocumentSession) -> UInt64 {
        let id = ObjectIdentifier(session)
        precondition(
            registry.table[session: id].externalDiskEventGeneration < .max,
            "External disk-event generation exhausted"
        )
        registry.table[session: id].externalDiskEventGeneration += 1
        return registry.table[session: id].externalDiskEventGeneration
    }

    func clearExternalChangePromptIfOwned(by session: DocumentSession, canonicalURL: URL) {
        for window in registry.connectedWindows where window.shownSession === session {
            if let prompt = window.externalChangePrompt, exactFileURLSpellingMatches(prompt.fileURL, canonicalURL) {
                window.externalChangePrompt = nil
            }
        }
    }

    /// A descriptor-bound search activation observation is a disk ordering boundary just like
    /// a watcher event. Retire every older inspection/resolution before its observation is
    /// arbitrated, including when arbitration records a conflict and rejects the activation.
    func supersedeExternalWorkAfterWorkspaceSearchObservation(for session: DocumentSession, canonicalURL: URL) {
        guard let stateURL = sessionStateURL(for: session),
              exactFileURLSpellingMatches(stateURL, canonicalURL) else { return }
        let diskGen = advanceExternalDiskEventGeneration(for: session)
        registry.cancelExternalDiskInspectionTask(for: ObjectIdentifier(session))
        guard let intent = registry.table[url: canonicalURL].deferredExternalResolution else {
            supersedeExternalResolutionRead(for: session)
            return
        }
        guard refreshExternalResolutionIntentCapture(
            for: session, canonicalURL: canonicalURL, intent: intent, diskEventGeneration: diskGen
        ) else { return }
        supersedeExternalResolutionRead(for: session)
        restartExternalResolutionIfNeeded(for: session)
        if session === shownSession { restoreRecoveryPrompt(for: session) }
    }

    func refreshExternalResolutionIntentCapture(
        for session: DocumentSession, canonicalURL: URL,
        intent: DeferredExternalChangeResolution, diskEventGeneration: UInt64
    ) -> Bool {
        let id = ObjectIdentifier(session)
        guard var capture = registry.table[url: canonicalURL].externalResolutionIntentCapture,
              capture.intent == intent
        else {
            abortExternalResolutionAfterUnexpectedSourceChange(for: session)
            return false
        }
        if capture.sourceSnapshot.revision != session.version {
            guard let pending = registry.table[session: id].pendingExternalReloadApplication,
                  pending.session === session, pending.intent == intent,
                  pending.acceptedSourceSnapshot.revision == session.version
            else {
                abortExternalResolutionAfterUnexpectedSourceChange(for: session)
                return false
            }
            capture = ExternalResolutionIntentCapture(
                intent: intent,
                sourceSnapshot: EditorDocumentSourceSnapshot(source: session.text, revision: session.version),
                diskEventGeneration: capture.diskEventGeneration
            )
        }
        capture.diskEventGeneration = diskEventGeneration
        registry.table[url: canonicalURL].externalResolutionIntentCapture = capture
        return true
    }

    func supersedeExternalResolutionRead(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        registry.nextExternalReloadGeneration += 1
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
    }

    func abortExternalResolutionAfterUnexpectedSourceChange(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
        guard let url = sessionStateURL(for: session) else { return }
        registry.setDeferredExternalResolution(nil, for: url)
        registry.table[url: url].externalResolutionIntentCapture = nil
        restoreRecoveryPrompt(for: session)
    }

    func allPromptWindows() -> [WindowState] {
        var windows = registry.connectedWindows
        if !windows.contains(where: { $0 === windowState }) { windows.append(windowState) }
        return windows
    }

    /// Records which `handleExternalChange` producer ran — the call site forwarded down the
    /// refresh chain — with the authority state at record time.
    func traceExternalChange(for session: DocumentSession, advancingDiskEvent: Bool, fileID: StaticString, line: UInt) {
        #if DEBUG
            let name = session.fileURL?.lastPathComponent ?? "untitled"
            let auth = editorReplaceAuthorizationDecision(for: session)
            editorFindHost.traceReplaceBarAction(
                "handleExternalChange file=\(name) advancing=\(advancingDiskEvent) "
                    + "authorityGen=\(editorReplaceAuthorityGeneration) authorization=\(auth)",
                fileID: fileID, line: line
            )
        #endif
    }
}
