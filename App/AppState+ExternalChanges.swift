import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    static let externalInspectionTransientRetryDelays: [UInt64] = [200_000_000, 500_000_000, 1_000_000_000]

    func isExternalSourceMutationFenced(for session: DocumentSession) -> Bool {
        let rec = registry[session]
        if rec.externalReloadTask != nil || rec.pendingExternalReloadApplication != nil { return true }
        return sessionStateURL(for: session).map { registry[$0].deferredExternalResolution != nil } ?? false
    }

    func canPublishEditorSourceDuringExternalResolution(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession
    ) -> Bool {
        guard isExternalSourceMutationFenced(for: session) else { return true }
        let rec = registry[session]
        guard rec.externalReloadTask == nil, rec.pendingExternalReloadApplication == nil else { return false }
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
        let (key, session) = (prompt.fileURL, shownSession)
        guard let stateURL = sessionStateURL(for: session), stateURL.matchesPath(key),
              registry[key].pendingExternalText != nil || registry[key].pendingExternalFileVersion != nil
        else { windowState.externalChangePrompt = nil; return }
        registry.cancelExternalDiskInspectionTask(for: ObjectIdentifier(session))
        registry.setDeferredExternalResolution(intent, for: key)
        registry[key].externalResolutionIntentCapture = .init(
            intent: intent, sourceSnapshot: .init(source: session.text, revision: session.version),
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
        guard !hasPendingEditorSource(for: session), let url = sessionStateURL(for: session),
              let intent = registry[url].deferredExternalResolution
        else { return }
        startExternalResolutionRead(for: session, canonicalURL: url, intent: intent)
    }

    func synchronizePendingExternalReloadIfPossible(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard var app = registry[id].pendingExternalReloadApplication, app.session === session,
              let op = registry[id].externalReloadTask,
              op.token == app.token, op.generation == app.generation,
              session.version == app.acceptedSourceSnapshot.revision
        else {
            if registry[id].pendingExternalReloadApplication?.session === session {
                abortExternalResolutionAfterUnexpectedSourceChange(for: session)
            }
            return
        }
        let live = liveEditorDocumentBindingInstallations(for: session)
        app.synchronizedInstallations.formIntersection(live)
        for inst in live where !app.synchronizedInstallations.contains(inst) {
            if registry.editorBindingInstallations[inst] === session,
               let sync = registry.editorDocumentSourceSynchronizers[inst], sync(app.acceptedSourceSnapshot)
            { app.synchronizedInstallations.insert(inst) }
        }
        registry.setPendingExternalReloadApplication(app, for: id)
        if liveEditorDocumentBindingInstallations(for: session).isSubset(of: app.synchronizedInstallations) {
            finalizeExternalResolution(app)
        }
    }

    func handleCurrentDocumentExternalChange(fileID: StaticString = #fileID, line: UInt = #line) {
        handleExternalChange(for: shownSession, fileID: fileID, line: line)
    }

    func isAddressableExternalResolutionSession(_ session: DocumentSession, canonicalURL: URL) -> Bool {
        guard let stateURL = sessionStateURL(for: session), stateURL.matchesPath(canonicalURL) else { return false }
        return registry.contains(
            session,
            in: [.windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations]
        )
    }

    func handleExternalChange(
        for session: DocumentSession, advancingDiskEvent: Bool = true,
        fileID: StaticString = #fileID, line: UInt = #line
    ) {
        traceExternalChange(for: session, advancingDiskEvent: advancingDiskEvent, fileID: fileID, line: line)
        let id = ObjectIdentifier(session); let rec = registry[id]
        guard !rec.hasMutationWriteFence, !rec.hasIndeterminateMutation else { return }
        if rec.indeterminateWrite != nil { refreshIndeterminateFileWriteReconciliation(for: session); return }
        guard let stateURL = sessionStateURL(for: session) else { return }
        guard let location = retainedManagedSessionLocation(for: session), location.fileURL.matchesPath(stateURL) else {
            if !FileManager.default.fileExists(atPath: stateURL.path(percentEncoded: false)) {
                markSessionDetachedFromMissingFile(session, url: stateURL)
            }
            return
        }
        let diskGen = advancingDiskEvent
            ? advanceExternalDiskEventGeneration(for: session) : currentExternalDiskEventGeneration(for: session)
        registry.cancelExternalDiskInspectionTask(for: id)
        if let intent = registry[stateURL].deferredExternalResolution {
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
        for session: DocumentSession, canonicalURL stateURL: URL, location: FSLocation,
        diskEventGeneration: UInt64, transientRetry: Int = 0
    ) {
        let (id, token) = (ObjectIdentifier(session), UUID())
        let lifecycle = currentSessionLifecycleGeneration(for: session)
        let snapshot = EditorDocumentSourceSnapshot(source: session.text, revision: session.version)
        let (reader, preparer) = (registry.coherentFileReader, registry.externalReloadApplicationPreparer)
        let ctx = ExternalDiskInspectionReadContext(
            canonicalURL: stateURL, location: location, token: token,
            lifecycleGeneration: lifecycle, diskEventGeneration: diskEventGeneration, transientRetry: transientRetry
        )
        let delay = transientRetry > 0 ? Self.externalInspectionTransientRetryDelays[transientRetry - 1] : 0
        let task = Task { @MainActor [weak self, weak session] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay); guard !Task.isCancelled else { return } }
            let prepared = await prepareExternalFileRead(
                at: location, reader: reader, applicationPreparer: preparer, sourceSnapshot: snapshot
            )
            guard !Task.isCancelled, let self, let session else { return }
            completeExternalDiskInspection(prepared, session: session, context: ctx)
        }
        registry.setExternalDiskInspectionTask(.init(
            token: token, session: session, canonicalURL: stateURL, location: location,
            lifecycleGeneration: lifecycle, diskEventGeneration: diskEventGeneration,
            sourceSnapshot: snapshot, task: task, transientRetry: transientRetry
        ), for: id)
    }

    func isUneditedSinceCleanDetach(_ session: DocumentSession, at url: URL) -> Bool {
        guard let rec = registry[session].cleanDetachedRecord else { return false }
        return rec.revision == session.version && rec.stateURL.matchesPath(url) && !hasPendingEditorSource(for: session)
    }

    static func isTransientExternalReadOutcome(_ outcome: WorkspaceCoherentFileReadOutcome) -> Bool {
        switch outcome {
        case .namespaceChanged, .unstable, .unreadable: true
        case .loaded, .missing, .symbolicLink, .notRegularFile, .invalidUTF8, .cancelled: false
        }
    }

    func recordKnownDiskText(_ text: String, for url: URL, modificationDate: Date? = nil) {
        registry[url].lastKnownDiskHash = Self.contentHash(text)
        registry[url].lastKnownDiskModificationDate = modificationDate ?? Self.contentModificationDate(for: url)
    }

    func clearSessionState(
        for session: DocumentSession, fallbackURL: URL? = nil, removesEditorBindingRegistration: Bool = true
    ) {
        let id = ObjectIdentifier(session)
        var keys = Set(registry.warmSessionURLs(for: session))
        if let url = sessionStateURL(for: session) { keys.insert(url) }
        if let fallbackURL { keys.insert(fallbackURL) }
        clearSessionTracking(for: session, removesBinding: removesEditorBindingRegistration, clearMutation: false)
        for key in keys {
            clearURLKeyedSessionState(at: key, removing: session)
        }
        registry[id].externalDiskEventGeneration = 0
    }

    /// Shared teardown for `clearSessionState`, `discardRetiredEditorDocumentSession`, and `finishSessionEviction`.
    func clearSessionTracking(
        for session: DocumentSession, removesBinding: Bool, clearMutation: Bool, cancelsDiskInspection: Bool = true
    ) {
        let id = ObjectIdentifier(session)
        if cancelsDiskInspection { registry.cancelExternalDiskInspectionTask(for: id) }
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id); cancelAutosave(for: session)
        if removesBinding { removeEditorDocumentBindingRegistration(for: session) }
        registry[id].anchoredFileBinding = nil; registry[id].unanchoredOwnershipProof = nil
        registry[id].cleanDetachedRecord = nil; discardEditorImageAssetDocumentAuthority(for: session)
        registry.setIndeterminateWrite(nil, for: id); registry[id].indeterminateWriteContext = nil
        if clearMutation { registry.setIndeterminateMutation(false, for: id) }
    }

    private func clearURLKeyedSessionState(at key: URL, removing session: DocumentSession) {
        registry.removeWarmSession(session, at: key)
        guard !workspaceMutationManagedSessions().contains(where: {
            $0 !== session && sessionStateURL(for: $0)?.matchesPath(key) == true
        }) else { return }
        registry.sessionPolicy.remove(key)
        registry[key].lastKnownDiskHash = nil; registry[key].lastKnownDiskModificationDate = nil
        clearExternalChangeConflict(at: key)
        registry.setDeferredExternalResolution(nil, for: key); registry[key].externalResolutionIntentCapture = nil
        registry.setDetached(false, for: key)
        for window in allPromptWindows() {
            window.clearFilePrompts(matching: key)
            if window.indeterminateFileWriteReconciliationPrompt?.fileURL.matchesPath(key) == true {
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
    }

    func markSessionDetachedFromMissingFile(_ session: DocumentSession, url: URL) {
        let id = ObjectIdentifier(session)
        registry.cancelExternalDiskInspectionTask(for: id); registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id); registry.setDetached(true, for: url)
        clearExternalChangeConflict(at: url)
        registry.setDeferredExternalResolution(nil, for: url); registry[url].externalResolutionIntentCapture = nil
        registry[url].lastKnownDiskHash = nil; registry[url].lastKnownDiskModificationDate = nil
        registry.sessionPolicy.updateDirtyState(for: url, isDirty: true); cancelAutosave(for: session)
        if !session.isDirty {
            session.reset(text: session.text, url: session.fileURL, fileKind: session.fileKind, isDirty: true)
            registry[id].cleanDetachedRecord = .init(stateURL: url, revision: session.version)
        } else if !isUneditedSinceCleanDetach(session, at: url) { registry[id].cleanDetachedRecord = nil }
        restoreRecoveryPrompt(for: session)
    }

    nonisolated static func contentHash(_ text: String) -> String {
        WorkspaceSearchContentFingerprint(text: text).sha256Digest
    }

    static func contentModificationDate(for url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    static func modificationDate(from metadata: WorkspaceCoherentFileMetadata) -> Date {
        Date(timeIntervalSince1970: Double(metadata.modificationSeconds)
            + Double(metadata.modificationNanoseconds) / 1_000_000_000)
    }

    func currentExternalDiskEventGeneration(for session: DocumentSession) -> UInt64 {
        registry[session].externalDiskEventGeneration
    }

    @discardableResult
    func advanceExternalDiskEventGeneration(for session: DocumentSession) -> UInt64 {
        precondition(registry[session].externalDiskEventGeneration < .max, "External disk-event generation exhausted")
        registry[session].externalDiskEventGeneration += 1
        return registry[session].externalDiskEventGeneration
    }

    func clearExternalChangePromptIfOwned(by session: DocumentSession, canonicalURL: URL) {
        for window in registry.connectedWindows
            where window.shownSession === session && window.externalChangePrompt?.fileURL
            .matchesPath(canonicalURL) == true
        {
            window.externalChangePrompt = nil
        }
    }

    func supersedeExternalWorkAfterWorkspaceSearchObservation(for session: DocumentSession, canonicalURL: URL) {
        guard let stateURL = sessionStateURL(for: session), stateURL.matchesPath(canonicalURL) else { return }
        let diskGen = advanceExternalDiskEventGeneration(for: session)
        registry.cancelExternalDiskInspectionTask(for: ObjectIdentifier(session))
        guard let intent = registry[canonicalURL].deferredExternalResolution else {
            supersedeExternalResolutionRead(for: session); return
        }
        guard refreshExternalResolutionIntentCapture(
            for: session, canonicalURL: canonicalURL, intent: intent, diskEventGeneration: diskGen
        ) else { return }
        supersedeExternalResolutionRead(for: session); restartExternalResolutionIfNeeded(for: session)
        if session === shownSession { restoreRecoveryPrompt(for: session) }
    }

    func refreshExternalResolutionIntentCapture(
        for session: DocumentSession, canonicalURL: URL,
        intent: DeferredExternalChangeResolution, diskEventGeneration: UInt64
    ) -> Bool {
        guard var capture = registry[canonicalURL].externalResolutionIntentCapture, capture.intent == intent else {
            abortExternalResolutionAfterUnexpectedSourceChange(for: session); return false
        }
        if capture.sourceSnapshot.revision != session.version {
            guard let pending = registry[session].pendingExternalReloadApplication,
                  pending.session === session, pending.intent == intent,
                  pending.acceptedSourceSnapshot.revision == session.version
            else { abortExternalResolutionAfterUnexpectedSourceChange(for: session); return false }
            capture = .init(
                intent: intent, sourceSnapshot: .init(source: session.text, revision: session.version),
                diskEventGeneration: capture.diskEventGeneration
            )
        }
        capture.diskEventGeneration = diskEventGeneration
        registry[canonicalURL].externalResolutionIntentCapture = capture; return true
    }

    func supersedeExternalResolutionRead(for session: DocumentSession) {
        let id = ObjectIdentifier(session); registry.nextExternalReloadGeneration += 1
        registry.cancelExternalReloadTask(for: id); registry.setPendingExternalReloadApplication(nil, for: id)
    }

    func abortExternalResolutionAfterUnexpectedSourceChange(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        registry.cancelExternalReloadTask(for: id); registry.setPendingExternalReloadApplication(nil, for: id)
        guard let url = sessionStateURL(for: session) else { return }
        registry.setDeferredExternalResolution(nil, for: url); registry[url].externalResolutionIntentCapture = nil
        restoreRecoveryPrompt(for: session)
    }

    func allPromptWindows() -> [WindowState] {
        var windows = registry.connectedWindows
        if !windows.contains(where: { $0 === windowState }) { windows.append(windowState) }
        return windows
    }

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
