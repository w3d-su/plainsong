import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ExternalResolutionReadContext {
    let canonicalURL: URL, location: FSLocation, token: UUID
    let generation: UInt64, lifecycleGeneration: UInt64, intent: DeferredExternalChangeResolution
}

@MainActor
extension AppState {
    func startExternalResolutionRead(
        for session: DocumentSession, canonicalURL: URL, intent: DeferredExternalChangeResolution
    ) {
        guard let stateURL = sessionStateURL(for: session), stateURL.matchesPath(canonicalURL),
              let location = retainedManagedSessionLocation(for: session), location.fileURL.matchesPath(canonicalURL),
              registry[canonicalURL].deferredExternalResolution == intent
        else { return }
        guard let capture = registry[canonicalURL].externalResolutionIntentCapture,
              capture.intent == intent, capture.sourceSnapshot.revision == session.version,
              capture.diskEventGeneration == currentExternalDiskEventGeneration(for: session)
        else { abortExternalResolutionAfterUnexpectedSourceChange(for: session); return }
        let (id, lifecycle) = (ObjectIdentifier(session), currentSessionLifecycleGeneration(for: session))
        if let existing = registry[id].externalReloadTask, existing.session === session,
           existing.canonicalURL.matchesPath(canonicalURL), existing.location == location,
           existing.lifecycleGeneration == lifecycle,
           existing.sourceSnapshot.revision == capture.sourceSnapshot.revision,
           existing.diskEventGeneration == capture.diskEventGeneration, existing.intent == intent
        { return }
        supersedeExternalResolutionRead(for: session); registry.nextExternalReloadGeneration += 1
        let (gen, token) = (registry.nextExternalReloadGeneration, UUID())
        let (reader, preparer) = (registry.coherentFileReader, registry.externalReloadApplicationPreparer)
        let ctx = ExternalResolutionReadContext(
            canonicalURL: canonicalURL, location: location, token: token,
            generation: gen, lifecycleGeneration: lifecycle, intent: intent
        )
        let task = Task { @MainActor [weak self, weak session] in
            let prepared = await prepareExternalFileRead(
                at: location, reader: reader, applicationPreparer: preparer, sourceSnapshot: capture.sourceSnapshot
            )
            guard !Task.isCancelled, let self, let session else { return }
            handleExternalResolutionRead(prepared, session: session, context: ctx)
        }
        registry.setExternalReloadTask(.init(
            token: token, generation: gen, session: session, canonicalURL: canonicalURL, location: location,
            lifecycleGeneration: lifecycle, sourceSnapshot: capture.sourceSnapshot,
            diskEventGeneration: capture.diskEventGeneration, intent: intent, task: task
        ), for: id)
    }

    func finalizeExternalResolution(_ app: PendingExternalReloadApplication) {
        let session = app.session; let id = ObjectIdentifier(session)
        guard let op = registry[id].externalReloadTask, op.token == app.token, op.generation == app.generation,
              registry[app.canonicalURL].deferredExternalResolution == app.intent,
              app.intent == .reload || session.version == app.acceptedSourceSnapshot.revision,
              let obs = externalObservation(
                  from: app.payload, location: op.location, canonicalURL: app.canonicalURL,
                  preparedImageAssetAuthority: app.preparedImageAssetAuthority
              ), adoptObservedRetainedFileVersion(obs, for: session)
        else { markSessionDetachedFromMissingFile(session, url: app.canonicalURL); return }
        if app.intent == .keepMine { session.rebaseSavedText(to: obs.file.text) }
        clearAcceptedExternalResolution(app, observation: obs, session: session)
        if app.intent == .reload {
            registry.sessionPolicy.updateDirtyState(for: app.canonicalURL, isDirty: false)
            cancelAutosave(for: session); notifyWindowsAfterExternalContentReplacement(for: session)
        } else {
            registry.sessionPolicy.updateDirtyState(for: app.canonicalURL, isDirty: session.isDirty)
            scheduleAutosave(for: session)
        }
        finishRetiredEditorDocumentSessionIfPossible(for: session)
        editorReplaceExternalResolutionDidComplete(for: session)
    }

    func completeExternalDiskInspection(
        _ prepared: PreparedExternalFileRead, session: DocumentSession, context: ExternalDiskInspectionReadContext
    ) {
        defer { releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session) }
        let id = ObjectIdentifier(session)
        guard let insp = registry[id].externalDiskInspectionTask, insp.token == context.token, insp.session === session,
              insp.canonicalURL.matchesPath(context.canonicalURL), insp.location == context.location,
              insp.lifecycleGeneration == context.lifecycleGeneration,
              insp.diskEventGeneration == context.diskEventGeneration
        else { return }
        registry.setExternalDiskInspectionTask(nil, for: id)
        guard isSessionReadContextStillCurrent(
            session, canonicalURL: context.canonicalURL, location: context.location,
            lifecycle: context.lifecycleGeneration, diskGen: context.diskEventGeneration
        ) else { finishRetiredEditorDocumentSessionIfPossible(for: session); return }
        defer {
            finishRetiredEditorDocumentSessionIfPossible(for: session)
            if session.isDirty, canAutosave(session: session) { scheduleAutosave(for: session) }
        }
        switch prepared.outcome {
        case let .loaded(snapshot):
            guard let payload = prepared.payload, payloadMatchesSnapshot(payload, snapshot) else {
                retryOrDetachDiskInspection(session: session, context: context, allowRetry: true); return
            }
            applyExternalDiskInspection(
                payload, preparedImageAuthority: prepared.imageAssetAuthority,
                sourceSnapshot: insp.sourceSnapshot, session: session, context: context
            )
        case .missing, .symbolicLink, .notRegularFile, .unreadable, .invalidUTF8, .namespaceChanged, .unstable:
            let canRetry = Self.isTransientExternalReadOutcome(prepared.outcome) && !registry[context.canonicalURL]
                .isDetached
            retryOrDetachDiskInspection(session: session, context: context, allowRetry: canRetry)
        case .cancelled: break
        }
    }

    private func retryOrDetachDiskInspection(
        session: DocumentSession, context: ExternalDiskInspectionReadContext, allowRetry: Bool
    ) {
        if allowRetry, context.transientRetry < Self.externalInspectionTransientRetryDelays.count {
            startExternalDiskInspection(
                for: session, canonicalURL: context.canonicalURL, location: context.location,
                diskEventGeneration: context.diskEventGeneration, transientRetry: context.transientRetry + 1
            )
        } else { markSessionDetachedFromMissingFile(session, url: context.canonicalURL) }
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
        else { registry.setExternalReloadTask(nil, for: id); restartExternalResolutionIfNeeded(for: session); return }
        guard !hasPendingEditorSource(for: session) else { registry.setExternalReloadTask(nil, for: id); return }
        switch prepared.outcome {
        case let .loaded(snapshot):
            applyLoadedExternalResolution(prepared, snapshot: snapshot, op: op, session: session, context: context)
        case .missing, .symbolicLink, .notRegularFile, .unreadable, .invalidUTF8, .namespaceChanged, .unstable:
            registry.setExternalReloadTask(nil, for: id)
            markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
        case .cancelled:
            registry.setExternalReloadTask(nil, for: id); restartExternalResolutionIfNeeded(for: session)
        }
    }

    private func applyLoadedExternalResolution(
        _ prepared: PreparedExternalFileRead, snapshot: WorkspaceCoherentFileSnapshot,
        op: ExternalReloadTask, session: DocumentSession, context: ExternalResolutionReadContext
    ) {
        let id = ObjectIdentifier(session)
        guard let payload = prepared.payload, payloadMatchesSnapshot(payload, snapshot),
              !hasConflictingPhysicalSessionOwnership(snapshot.metadata.identity, excluding: session)
        else {
            registry.setExternalReloadTask(nil, for: id)
            markSessionDetachedFromMissingFile(session, url: context.canonicalURL); return
        }
        let acceptedSnapshot: EditorDocumentSourceSnapshot
        if context.intent == .reload {
            guard let fileKind = FileKind(url: context.canonicalURL) else {
                registry.setExternalReloadTask(nil, for: id)
                markSessionDetachedFromMissingFile(session, url: context.canonicalURL); return
            }
            registry[id].writerInstallation = nil
            guard session.reset(
                precomputedTextTransition: payload.textTransition, url: context.canonicalURL,
                fileKind: fileKind, isDirty: false
            ) else { abortExternalResolutionAfterUnexpectedSourceChange(for: session); return }
            notifyEditorFindExternalContentDidReplace(inWindowsShowing: session)
            acceptedSnapshot = .init(source: payload.snapshot.text, revision: session.version)
        } else { acceptedSnapshot = op.sourceSnapshot }
        registry.setPendingExternalReloadApplication(.init(
            token: context.token, generation: context.generation, session: session,
            canonicalURL: context.canonicalURL, payload: payload,
            preparedImageAssetAuthority: prepared.imageAssetAuthority,
            acceptedSourceSnapshot: acceptedSnapshot, intent: context.intent, synchronizedInstallations: []
        ), for: id)
        synchronizePendingExternalReloadIfPossible(for: session)
    }

    private func applyExternalDiskInspection(
        _ payload: ExternalReloadApplicationPayload,
        preparedImageAuthority: PreparedEditorImageAssetDocumentAuthority?,
        sourceSnapshot: EditorDocumentSourceSnapshot, session: DocumentSession,
        context: ExternalDiskInspectionReadContext
    ) {
        let canonicalURL = context.canonicalURL
        guard let obs = externalObservation(
            from: payload, location: context.location, canonicalURL: canonicalURL,
            preparedImageAssetAuthority: preparedImageAuthority
        ), !hasConflictingPhysicalSessionOwnership(obs.identity, excluding: session)
        else { markSessionDetachedFromMissingFile(session, url: canonicalURL); return }
        let changed = observedRetainedFileVersionDiffers(obs, for: session)
        let urlRec = registry[canonicalURL]
        let hasConflict = urlRec.pendingExternalText != nil || urlRec.pendingExternalFileVersion != nil
        let isDetached = urlRec.isDetached
        if !changed, !hasConflict, !isDetached {
            recordKnownSessionDiskText(obs.file.text, for: session, canonicalURL: canonicalURL); return
        }
        let isClean = isDetached ? isUneditedSinceCleanDetach(session, at: canonicalURL) : !session.isDirty
        guard isClean, !hasPendingEditorSource(for: session), session.version == sourceSnapshot.revision,
              adoptObservedRetainedFileVersion(obs, for: session),
              session.reset(
                  precomputedTextTransition: payload.textTransition, url: canonicalURL,
                  fileKind: obs.file.fileKind, isDirty: false
              )
        else { recordExternalChangeConflict(obs, for: session, canonicalURL: canonicalURL); return }
        notifyEditorFindExternalContentDidReplace(inWindowsShowing: session)
        clearExternalChangeConflict(at: canonicalURL); registry.setDetached(false, for: canonicalURL)
        registry[session].cleanDetachedRecord = nil
        recordKnownSessionDiskText(obs.file.text, for: session, canonicalURL: canonicalURL)
        registry.sessionPolicy.updateDirtyState(for: canonicalURL, isDirty: false)
        for window in registry.connectedWindows where window.shownSession === session {
            window.clearAllFilePrompts()
        }
        notifyWindowsAfterExternalContentReplacement(for: session)
        if isDetached { restoreRecoveryPrompt(for: session) }
    }

    private func clearAcceptedExternalResolution(
        _ app: PendingExternalReloadApplication, observation: ObservedRetainedFileVersion, session: DocumentSession
    ) {
        let (id, url) = (ObjectIdentifier(session), app.canonicalURL)
        recordKnownSessionDiskText(observation.file.text, for: session, canonicalURL: url)
        clearExternalChangeConflict(at: url); registry.setDeferredExternalResolution(nil, for: url)
        registry[url].externalResolutionIntentCapture = nil; registry.setDetached(false, for: url)
        registry.setIndeterminateWrite(nil, for: id); registry[id].indeterminateWriteContext = nil
        registry.setPendingExternalReloadApplication(nil, for: id); registry.setExternalReloadTask(nil, for: id)
        for window in allPromptWindows() where window.shownSession === session {
            if window.missingFilePrompt?.fileURL.matchesPath(url) == true { window.missingFilePrompt = nil }
            if window.indeterminateFileWriteReconciliationPrompt?.fileURL.matchesPath(url) == true {
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
        clearExternalChangePromptIfOwned(by: session, canonicalURL: url)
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
        _ payload: ExternalReloadApplicationPayload, _ snapshot: WorkspaceCoherentFileSnapshot
    ) -> Bool {
        payload.snapshot.metadata == snapshot.metadata && payload.snapshot.sha256Digest == snapshot.sha256Digest
            && payload.snapshot.exactBytes.count == snapshot.exactBytes.count
    }

    private func externalObservation(
        from payload: ExternalReloadApplicationPayload, location: FSLocation,
        canonicalURL: URL, preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
    ) -> ObservedRetainedFileVersion? {
        guard let fileKind = FileKind(url: canonicalURL) else { return nil }
        return .init(
            location: location, file: .init(url: canonicalURL, text: payload.snapshot.text, fileKind: fileKind),
            identity: payload.snapshot.metadata.identity, sha256Digest: payload.snapshot.sha256Digest,
            preparedImageAssetAuthority: preparedImageAssetAuthority
        )
    }

    private func notifyWindowsAfterExternalContentReplacement(for session: DocumentSession) {
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) { facades.insert(self, at: 0) }
        for facade in facades where facade.shownSession === session {
            facade.scheduleCompletionWorkspaceRefresh()
        }
        var searchTargets = sharedWorkspaceFacades
        for facade in facades where !searchTargets.contains(where: { $0 === facade })
            && (facade.shownSession === session || facade.workspaceRootContext === workspaceRootContext)
        {
            searchTargets.append(facade)
        }
        for facade in searchTargets {
            facade.restartActiveWorkspaceSearchWithFreshOverlays()
        }
    }

    func traceWorkspaceWatcherDelivery(
        dropReason: String?, watcher: WorkspaceEventWatcher?, fileID: StaticString, line: UInt
    ) {
        #if DEBUG
            let status = dropReason.map { "dropped reason=\($0)" } ?? "accepted"
            let hopID = watcher.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
            let installedID = workspaceRootContext.workspaceWatcher
                .map { String(describing: ObjectIdentifier($0)) } ?? "nil"
            let stopped = watcher.map { String($0.isStopped) } ?? "nil"
            editorFindHost.traceReplaceBarAction(
                "watcherHop \(status) hop=\(hopID) installed=\(installedID) isStopped=\(stopped)",
                fileID: fileID, line: line
            )
        #endif
    }
}
