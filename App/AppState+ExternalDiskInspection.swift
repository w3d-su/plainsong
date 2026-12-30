import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ExternalResolutionReadContext {
    let canonicalURL: URL, location: FSLocation, token: UUID
    let generation: UInt64, lifecycleGeneration: UInt64, intent: DeferredExternalChangeResolution
}

@MainActor extension AppState {
    func startExternalResolutionRead(
        for session: DocumentSession, canonicalURL: URL, intent: DeferredExternalChangeResolution
    ) {
        guard sessionStateURL(for: session)?.matchesPath(canonicalURL) == true,
              let location = retainedManagedSessionLocation(for: session), location.fileURL.matchesPath(canonicalURL),
              registry[canonicalURL].deferredExternalResolution == intent else { return }
        guard let capture = registry[canonicalURL].externalResolutionIntentCapture,
              capture.intent == intent, capture.sourceSnapshot.revision == session.version,
              capture.diskEventGeneration == currentExternalDiskEventGeneration(for: session)
        else { abortExternalResolutionAfterUnexpectedSourceChange(for: session); return }
        let id = ObjectIdentifier(session), lifecycle = currentSessionLifecycleGeneration(for: session)
        if let existing = registry[id].externalReloadTask, existing.session === session,
           existing.canonicalURL.matchesPath(canonicalURL), existing.location == location,
           existing.lifecycleGeneration == lifecycle,
           existing.sourceSnapshot.revision == capture.sourceSnapshot.revision,
           existing.diskEventGeneration == capture.diskEventGeneration, existing.intent == intent { return }
        supersedeExternalResolutionRead(for: session); registry.nextExternalReloadGeneration += 1
        let gen = registry.nextExternalReloadGeneration, token = UUID()
        let reader = registry.coherentFileReader, preparer = registry.externalReloadApplicationPreparer
        let ctx = ExternalResolutionReadContext(canonicalURL: canonicalURL, location: location, token: token,
                                                generation: gen, lifecycleGeneration: lifecycle, intent: intent)
        let task = Task { @MainActor [weak self, weak session] in
            let prepared = await prepareExternalFileRead(
                at: location, reader: reader, applicationPreparer: preparer, sourceSnapshot: capture.sourceSnapshot
            )
            guard !Task.isCancelled, let self, let session else { return }
            handleExternalResolutionRead(prepared, session: session, context: ctx)
        }
        registry.set(\.externalReloadTask, .init(
            token: token, generation: gen, session: session, canonicalURL: canonicalURL, location: location,
            lifecycleGeneration: lifecycle, sourceSnapshot: capture.sourceSnapshot,
            diskEventGeneration: capture.diskEventGeneration, intent: intent, task: task
        ), for: id)
    }

    func finalizeExternalResolution(_ app: PendingExternalReloadApplication) {
        let ses = app.session, id = ObjectIdentifier(ses), url = app.canonicalURL
        guard let op = registry[id].externalReloadTask, op.token == app.token, op.generation == app.generation,
              registry[url].deferredExternalResolution == app.intent,
              app.intent == .reload || ses.version == app.acceptedSourceSnapshot.revision,
              let obs = externalObservation(
                  from: app.payload, location: op.location, canonicalURL: url,
                  preparedImageAssetAuthority: app.preparedImageAssetAuthority
              ), adoptObservedRetainedFileVersion(obs, for: ses)
        else { markSessionDetachedFromMissingFile(ses, url: url); return }
        if app.intent == .keepMine { ses.rebaseSavedText(to: obs.file.text) }
        recordKnownSessionDiskText(obs.file.text, for: ses, canonicalURL: url)
        clearExternalChangeConflict(at: url); registry.set(\.deferredExternalResolution, nil, for: url)
        registry[url].externalResolutionIntentCapture = nil; registry.setDetached(false, for: url)
        registry.set(\.indeterminateWrite, nil, for: id); registry[id].indeterminateWriteContext = nil
        registry.set(\.pendingExternalReloadApplication, nil, for: id); registry.set(\.externalReloadTask, nil, for: id)
        for win in allPromptWindows() where win.shownSession === ses {
            if win.missingFilePrompt?.fileURL.matchesPath(url) == true { win.missingFilePrompt = nil }
            if win.indeterminateFileWriteReconciliationPrompt?.fileURL.matchesPath(url) == true {
                win.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
        clearExternalChangePromptIfOwned(by: ses, canonicalURL: url)
        if app.intent == .reload {
            registry.sessionPolicy.updateDirtyState(for: url, isDirty: false)
            cancelAutosave(for: ses); notifyWindowsAfterExternalContentReplacement(for: ses)
        } else {
            registry.sessionPolicy.updateDirtyState(for: url, isDirty: ses.isDirty); scheduleAutosave(for: ses)
        }
        finishRetiredEditorDocumentSessionIfPossible(for: ses); editorReplaceExternalResolutionDidComplete(for: ses)
    }

    func completeExternalDiskInspection(
        _ prepared: PreparedExternalFileRead, session: DocumentSession, context: ExternalDiskInspectionReadContext
    ) {
        defer { releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session) }
        let id = ObjectIdentifier(session)
        guard let insp = registry[id].externalDiskInspectionTask, insp.token == context.token, insp.session === session,
              insp.canonicalURL.matchesPath(context.canonicalURL), insp.location == context.location,
              insp.lifecycleGeneration == context.lifecycleGeneration,
              insp.diskEventGeneration == context.diskEventGeneration else { return }
        registry.set(\.externalDiskInspectionTask, nil, for: id)
        guard isSessionReadContextStillCurrent(
            session, canonicalURL: context.canonicalURL, location: context.location,
            lifecycle: context.lifecycleGeneration, diskGen: context.diskEventGeneration
        ) else { finishRetiredEditorDocumentSessionIfPossible(for: session); return }
        defer {
            finishRetiredEditorDocumentSessionIfPossible(for: session)
            if session.isDirty, canAutosave(session: session) { scheduleAutosave(for: session) }
        }
        let retryOrDetach: (Bool) -> Void = { allowRetry in
            if allowRetry, context.transientRetry < Self.externalInspectionTransientRetryDelays.count {
                self.startExternalDiskInspection(
                    for: session, canonicalURL: context.canonicalURL, location: context.location,
                    diskEventGeneration: context.diskEventGeneration, transientRetry: context.transientRetry + 1
                )
            } else { self.markSessionDetachedFromMissingFile(session, url: context.canonicalURL) }
        }
        switch prepared.outcome {
        case let .loaded(snapshot):
            guard let payload = prepared.payload, payloadMatchesSnapshot(payload, snapshot) else {
                retryOrDetach(true); return
            }
            applyExternalDiskInspection(payload, preparedImageAuthority: prepared.imageAssetAuthority,
                                        sourceSnapshot: insp.sourceSnapshot, session: session, context: context)
        case .namespaceChanged, .unstable, .unreadable: retryOrDetach(!registry[context.canonicalURL].isDetached)
        case .missing, .symbolicLink, .notRegularFile, .invalidUTF8: retryOrDetach(false)
        case .cancelled: break
        }
    }

    private func handleExternalResolutionRead(
        _ prepared: PreparedExternalFileRead, session: DocumentSession, context: ExternalResolutionReadContext
    ) {
        defer { releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session) }
        let id = ObjectIdentifier(session)
        guard let op = registry[id].externalReloadTask, op.token == context.token, op.generation == context.generation
        else { return }
        guard isSessionReadContextStillCurrent(
                  session, canonicalURL: context.canonicalURL, location: context.location,
                  lifecycle: context.lifecycleGeneration, diskGen: op.diskEventGeneration
              ), op.sourceSnapshot.revision == session.version,
              let capture = registry[context.canonicalURL].externalResolutionIntentCapture,
              capture.intent == context.intent, capture.sourceSnapshot.revision == op.sourceSnapshot.revision,
              capture.diskEventGeneration == op.diskEventGeneration,
              registry[context.canonicalURL].deferredExternalResolution == context.intent
        else {
            registry.set(\.externalReloadTask, nil, for: id); restartExternalResolutionIfNeeded(for: session); return
        }
        guard !hasPendingEditorSource(for: session) else { registry.set(\.externalReloadTask, nil, for: id); return }
        switch prepared.outcome {
        case let .loaded(snapshot):
            applyLoadedExternalResolution(prepared, snapshot: snapshot, op: op, session: session, context: context)
        case .cancelled:
            registry.set(\.externalReloadTask, nil, for: id); restartExternalResolutionIfNeeded(for: session)
        default:
            registry.set(\.externalReloadTask, nil, for: id)
            markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
        }
    }

    private func applyLoadedExternalResolution(
        _ prepared: PreparedExternalFileRead, snapshot: WorkspaceCoherentFileSnapshot,
        op: ExternalReloadTask, session: DocumentSession, context: ExternalResolutionReadContext
    ) {
        let id = ObjectIdentifier(session), fail = {
            self.registry.set(\.externalReloadTask, nil, for: id)
            self.markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
        }
        guard let payload = prepared.payload, payloadMatchesSnapshot(payload, snapshot),
              !hasConflictingPhysicalSessionOwnership(snapshot.metadata.identity, excluding: session)
        else { fail(); return }
        let acceptedSnapshot: EditorSrcSnap
        if context.intent == .reload {
            guard let fileKind = FileKind(url: context.canonicalURL) else { fail(); return }
            registry[id].writerInstallation = nil
            guard session.reset(
                precomputedTextTransition: payload.textTransition, url: context.canonicalURL,
                fileKind: fileKind, isDirty: false
            ) else { abortExternalResolutionAfterUnexpectedSourceChange(for: session); return }
            notifyEditorFindExternalContentDidReplace(inWindowsShowing: session)
            acceptedSnapshot = .init(source: payload.snapshot.text, revision: session.version)
        } else { acceptedSnapshot = op.sourceSnapshot }
        registry.set(\.pendingExternalReloadApplication, .init(
            token: context.token, generation: context.generation, session: session,
            canonicalURL: context.canonicalURL, payload: payload,
            preparedImageAssetAuthority: prepared.imageAssetAuthority,
            acceptedSourceSnapshot: acceptedSnapshot, intent: context.intent, synchronizedInstallations: []
        ), for: id)
        synchronizePendingExternalReloadIfPossible(for: session)
    }

    private func applyExternalDiskInspection(
        _ payload: ExternalReloadApplicationPayload, preparedImageAuthority: PrepImgAuth?,
        sourceSnapshot: EditorSrcSnap, session: DocumentSession, context: ExternalDiskInspectionReadContext
    ) {
        let url = context.canonicalURL
        guard let obs = externalObservation(
            from: payload, location: context.location, canonicalURL: url,
            preparedImageAssetAuthority: preparedImageAuthority
        ), !hasConflictingPhysicalSessionOwnership(obs.identity, excluding: session)
        else { markSessionDetachedFromMissingFile(session, url: url); return }
        let changed = observedRetainedFileVersionDiffers(obs, for: session)
        let urlRec = registry[url], isDetached = urlRec.isDetached
        if !changed, !urlRec.hasExternalConflict, !isDetached {
            recordKnownSessionDiskText(obs.file.text, for: session, canonicalURL: url); return
        }
        let isClean = isDetached ? isUneditedSinceCleanDetach(session, at: url) : !session.isDirty
        guard isClean, !hasPendingEditorSource(for: session), session.version == sourceSnapshot.revision,
              adoptObservedRetainedFileVersion(obs, for: session),
              session.reset(precomputedTextTransition: payload.textTransition, url: url,
                            fileKind: obs.file.fileKind, isDirty: false)
        else { recordExternalChangeConflict(obs, for: session, canonicalURL: url); return }
        notifyEditorFindExternalContentDidReplace(inWindowsShowing: session)
        clearExternalChangeConflict(at: url); registry.setDetached(false, for: url)
        registry[session].cleanDetachedRecord = nil
        recordKnownSessionDiskText(obs.file.text, for: session, canonicalURL: url)
        registry.sessionPolicy.updateDirtyState(for: url, isDirty: false)
        registry.connectedWindows.filter { $0.shownSession === session }.forEach { $0.clearAllFilePrompts() }
        notifyWindowsAfterExternalContentReplacement(for: session)
        if isDetached { restoreRecoveryPrompt(for: session) }
    }

    private func isSessionReadContextStillCurrent(
        _ session: DocumentSession, canonicalURL: URL, location: FSLocation, lifecycle: UInt64, diskGen: UInt64
    ) -> Bool {
        sessionStateURL(for: session)?.matchesPath(canonicalURL) == true
            && retainedManagedSessionLocation(for: session) == location
            && currentSessionLifecycleGeneration(for: session) == lifecycle
            && currentExternalDiskEventGeneration(for: session) == diskGen
            && isAddressableExternalResolutionSession(session, canonicalURL: canonicalURL)
    }

    private func payloadMatchesSnapshot(
        _ payload: ExternalReloadApplicationPayload, _ snap: WorkspaceCoherentFileSnapshot
    ) -> Bool {
        payload.snapshot.metadata == snap.metadata && payload.snapshot.sha256Digest == snap.sha256Digest
            && payload.snapshot.exactBytes.count == snap.exactBytes.count
    }

    private func externalObservation(
        from payload: ExternalReloadApplicationPayload, location: FSLocation,
        canonicalURL: URL, preparedImageAssetAuthority: PrepImgAuth?
    ) -> ObservedRetainedFileVersion? {
        FileKind(url: canonicalURL).map {
            .init(location: location, file: .init(url: canonicalURL, text: payload.snapshot.text, fileKind: $0),
                  identity: payload.snapshot.metadata.identity, sha256Digest: payload.snapshot.sha256Digest,
                  preparedImageAssetAuthority: preparedImageAssetAuthority)
        }
    }

    private func notifyWindowsAfterExternalContentReplacement(for session: DocumentSession) {
        let facades = allRegistryFacades
        facades.filter { $0.shownSession === session }.forEach { $0.scheduleCompletionWorkspaceRefresh() }
        var seen: Set<ObjectIdentifier> = []
        let targets = (sharedWorkspaceFacades + facades.filter {
            $0.shownSession === session || $0.workspaceRootContext === workspaceRootContext
        }).filter { seen.insert(ObjectIdentifier($0)).inserted }
        targets.forEach { $0.restartActiveWorkspaceSearchWithFreshOverlays() }
    }

    func traceWorkspaceWatcherDelivery(
        dropReason: String?, watcher: WorkspaceEventWatcher?, fileID: StaticString, line: UInt
    ) {
        #if DEBUG
            let status = dropReason.map { "dropped reason=\($0)" } ?? "accepted"
            let hopID = watcher.map { "\(ObjectIdentifier($0))" } ?? "nil"
            let instID = workspaceRootContext.workspaceWatcher.map { "\(ObjectIdentifier($0))" } ?? "nil"
            let stopped = watcher.map { "\($0.isStopped)" } ?? "nil"
            editorFindHost.traceReplaceBarAction(
                "watcherHop \(status) hop=\(hopID) installed=\(instID) isStopped=\(stopped)", fileID: fileID, line: line
            )
        #endif
    }
}
