import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ExternalResolutionReadContext {
    let canonicalURL: URL
    let location: WorkspaceFileSystemLocation
    let token: UUID
    let generation: UInt64
    let lifecycleGeneration: UInt64
    let intent: DeferredExternalChangeResolution
}

@MainActor
extension AppState {
    func startExternalResolutionRead(
        for session: DocumentSession, canonicalURL: URL, intent: DeferredExternalChangeResolution
    ) {
        guard let stateURL = sessionStateURL(for: session), exactFileURLSpellingMatches(stateURL, canonicalURL),
              let location = retainedManagedSessionLocation(for: session),
              exactFileURLSpellingMatches(location.fileURL, canonicalURL),
              registry.table[url: canonicalURL].deferredExternalResolution == intent
        else { return }
        guard let capture = registry.table[url: canonicalURL].externalResolutionIntentCapture,
              capture.intent == intent, capture.sourceSnapshot.revision == session.version,
              capture.diskEventGeneration == currentExternalDiskEventGeneration(for: session)
        else {
            abortExternalResolutionAfterUnexpectedSourceChange(for: session)
            return
        }

        let id = ObjectIdentifier(session)
        let lifecycle = currentSessionLifecycleGeneration(for: session)
        if let existing = registry.table[session: id].externalReloadTask, existing.session === session,
           exactFileURLSpellingMatches(existing.canonicalURL, canonicalURL), existing.location == location,
           existing.lifecycleGeneration == lifecycle,
           existing.sourceSnapshot.revision == capture.sourceSnapshot.revision,
           existing.diskEventGeneration == capture.diskEventGeneration, existing.intent == intent
        { return }

        supersedeExternalResolutionRead(for: session)
        registry.nextExternalReloadGeneration += 1
        let gen = registry.nextExternalReloadGeneration
        let token = UUID()
        let reader = registry.coherentFileReader
        let preparer = registry.externalReloadApplicationPreparer
        let ctx = ExternalResolutionReadContext(
            canonicalURL: canonicalURL, location: location, token: token,
            generation: gen, lifecycleGeneration: lifecycle, intent: intent
        )
        let task = Task { @MainActor [weak self, weak session] in
            let prepared = await prepareExternalFileRead(
                at: location, reader: reader, applicationPreparer: preparer, sourceSnapshot: capture.sourceSnapshot
            )
            guard !Task.isCancelled, let self, let session else { return }
            handleExternalResolutionRead(
                prepared.outcome, payload: prepared.payload,
                preparedImageAssetAuthority: prepared.imageAssetAuthority, session: session, context: ctx
            )
        }
        registry.setExternalReloadTask(ExternalReloadTask(
            token: token, generation: gen, session: session, canonicalURL: canonicalURL, location: location,
            lifecycleGeneration: lifecycle, sourceSnapshot: capture.sourceSnapshot,
            diskEventGeneration: capture.diskEventGeneration, intent: intent, task: task
        ), for: id)
    }

    func finalizeExternalResolution(_ application: PendingExternalReloadApplication) {
        let session = application.session
        let id = ObjectIdentifier(session)
        guard let operation = registry.table[session: id].externalReloadTask,
              operation.token == application.token, operation.generation == application.generation,
              registry.table[url: application.canonicalURL].deferredExternalResolution == application.intent,
              application.intent == .reload || session.version == application.acceptedSourceSnapshot.revision,
              let observation = externalObservation(
                  from: application.payload, location: operation.location,
                  canonicalURL: application.canonicalURL,
                  preparedImageAssetAuthority: application.preparedImageAssetAuthority
              ),
              adoptObservedRetainedFileVersion(observation, for: session)
        else {
            markSessionDetachedFromMissingFile(session, url: application.canonicalURL)
            return
        }

        if application.intent == .keepMine { session.rebaseSavedText(to: observation.file.text) }
        clearAcceptedExternalResolution(application, observation: observation, session: session)
        if application.intent == .reload {
            registry.sessionPolicy.updateDirtyState(for: application.canonicalURL, isDirty: false)
            cancelAutosave(for: session)
            notifyWindowsAfterExternalContentReplacement(for: session)
        } else {
            registry.sessionPolicy.updateDirtyState(for: application.canonicalURL, isDirty: session.isDirty)
            scheduleAutosave(for: session)
        }
        finishRetiredEditorDocumentSessionIfPossible(for: session)
        editorReplaceExternalResolutionDidComplete(for: session)
    }

    // swiftlint:disable:next function_body_length
    func completeExternalDiskInspection(
        _ prepared: PreparedExternalFileRead, session: DocumentSession, context: ExternalDiskInspectionReadContext
    ) {
        defer { releaseUnreferencedSessionOwnership(for: session) }
        let id = ObjectIdentifier(session)
        guard let inspection = registry.table[session: id].externalDiskInspectionTask,
              inspection.token == context.token, inspection.session === session,
              exactFileURLSpellingMatches(inspection.canonicalURL, context.canonicalURL),
              inspection.location == context.location,
              inspection.lifecycleGeneration == context.lifecycleGeneration,
              inspection.diskEventGeneration == context.diskEventGeneration
        else { return }
        guard let stateURL = sessionStateURL(for: session), exactFileURLSpellingMatches(stateURL, context.canonicalURL),
              retainedManagedSessionLocation(for: session) == context.location,
              currentSessionLifecycleGeneration(for: session) == context.lifecycleGeneration,
              currentExternalDiskEventGeneration(for: session) == context.diskEventGeneration,
              isAddressableExternalResolutionSession(session, canonicalURL: context.canonicalURL)
        else {
            registry.setExternalDiskInspectionTask(nil, for: id)
            finishRetiredEditorDocumentSessionIfPossible(for: session)
            return
        }
        registry.setExternalDiskInspectionTask(nil, for: id)
        defer {
            finishRetiredEditorDocumentSessionIfPossible(for: session)
            if session.isDirty, canAutosave(session: session) { scheduleAutosave(for: session) }
        }
        switch prepared.outcome {
        case let .loaded(snapshot):
            guard let payload = prepared.payload,
                  payload.snapshot.metadata == snapshot.metadata,
                  payload.snapshot.sha256Digest == snapshot.sha256Digest,
                  payload.snapshot.exactBytes.count == snapshot.exactBytes.count
            else {
                if context.transientRetry < Self.externalInspectionTransientRetryDelays.count {
                    startExternalDiskInspection(
                        for: session, canonicalURL: context.canonicalURL, location: context.location,
                        diskEventGeneration: context.diskEventGeneration, transientRetry: context.transientRetry + 1
                    )
                } else {
                    markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
                }
                return
            }
            applyExternalDiskInspection(
                payload, preparedImageAssetAuthority: prepared.imageAssetAuthority,
                sourceSnapshot: inspection.sourceSnapshot, session: session,
                canonicalURL: context.canonicalURL, location: context.location
            )
        case .missing, .symbolicLink, .notRegularFile, .unreadable, .invalidUTF8, .namespaceChanged, .unstable:
            if Self.isTransientExternalReadOutcome(prepared.outcome),
               context.transientRetry < Self.externalInspectionTransientRetryDelays.count,
               !registry.table[url: context.canonicalURL].isDetached
            {
                startExternalDiskInspection(
                    for: session, canonicalURL: context.canonicalURL, location: context.location,
                    diskEventGeneration: context.diskEventGeneration, transientRetry: context.transientRetry + 1
                )
            } else {
                markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
            }
        case .cancelled:
            break
        }
    }

    // swiftlint:disable:next function_body_length
    private func handleExternalResolutionRead(
        _ outcome: WorkspaceCoherentFileReadOutcome,
        payload: ExternalReloadApplicationPayload?,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?,
        session: DocumentSession,
        context: ExternalResolutionReadContext
    ) {
        defer { releaseUnreferencedSessionOwnership(for: session) }
        let id = ObjectIdentifier(session)
        guard let operation = registry.table[session: id].externalReloadTask,
              operation.token == context.token, operation.generation == context.generation
        else { return }
        guard let stateURL = sessionStateURL(for: session), exactFileURLSpellingMatches(stateURL, context.canonicalURL),
              retainedManagedSessionLocation(for: session) == context.location,
              currentSessionLifecycleGeneration(for: session) == context.lifecycleGeneration,
              operation.sourceSnapshot.revision == session.version,
              operation.diskEventGeneration == currentExternalDiskEventGeneration(for: session),
              let capture = registry.table[url: context.canonicalURL].externalResolutionIntentCapture,
              capture.intent == context.intent,
              capture.sourceSnapshot.revision == operation.sourceSnapshot.revision,
              capture.diskEventGeneration == operation.diskEventGeneration,
              registry.table[url: context.canonicalURL].deferredExternalResolution == context.intent,
              isAddressableExternalResolutionSession(session, canonicalURL: context.canonicalURL)
        else {
            registry.setExternalReloadTask(nil, for: id)
            restartExternalResolutionIfNeeded(for: session)
            return
        }
        guard !hasPendingEditorSource(for: session) else {
            registry.setExternalReloadTask(nil, for: id)
            return
        }

        switch outcome {
        case let .loaded(snapshot):
            guard let payload, payload.snapshot.metadata == snapshot.metadata,
                  payload.snapshot.sha256Digest == snapshot.sha256Digest,
                  payload.snapshot.exactBytes.count == snapshot.exactBytes.count,
                  !hasConflictingPhysicalSessionOwnership(snapshot.metadata.identity, excluding: session)
            else {
                registry.setExternalReloadTask(nil, for: id)
                markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
                return
            }
            let acceptedSnapshot: EditorDocumentSourceSnapshot
            if context.intent == .reload {
                guard let fileKind = FileKind(url: context.canonicalURL) else {
                    registry.setExternalReloadTask(nil, for: id)
                    markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
                    return
                }
                registry.table[session: id].writerInstallation = nil
                guard session.reset(
                    precomputedTextTransition: payload.textTransition,
                    url: context.canonicalURL, fileKind: fileKind, isDirty: false
                ) else {
                    abortExternalResolutionAfterUnexpectedSourceChange(for: session)
                    return
                }
                notifyEditorFindExternalContentDidReplace(inWindowsShowing: session)
                acceptedSnapshot = EditorDocumentSourceSnapshot(
                    source: payload.snapshot.text,
                    revision: session.version
                )
            } else {
                acceptedSnapshot = operation.sourceSnapshot
            }
            registry.setPendingExternalReloadApplication(PendingExternalReloadApplication(
                token: context.token, generation: context.generation, session: session,
                canonicalURL: context.canonicalURL, payload: payload,
                preparedImageAssetAuthority: preparedImageAssetAuthority,
                acceptedSourceSnapshot: acceptedSnapshot, intent: context.intent, synchronizedInstallations: []
            ), for: id)
            synchronizePendingExternalReloadIfPossible(for: session)
        case .missing, .symbolicLink, .notRegularFile, .unreadable, .invalidUTF8, .namespaceChanged, .unstable:
            registry.setExternalReloadTask(nil, for: id)
            markSessionDetachedFromMissingFile(session, url: context.canonicalURL)
        case .cancelled:
            registry.setExternalReloadTask(nil, for: id)
            restartExternalResolutionIfNeeded(for: session)
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func applyExternalDiskInspection(
        _ payload: ExternalReloadApplicationPayload,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?,
        sourceSnapshot: EditorDocumentSourceSnapshot,
        session: DocumentSession, canonicalURL: URL, location: WorkspaceFileSystemLocation
    ) {
        guard let observation = externalObservation(
            from: payload, location: location, canonicalURL: canonicalURL,
            preparedImageAssetAuthority: preparedImageAssetAuthority
        ), !hasConflictingPhysicalSessionOwnership(observation.identity, excluding: session)
        else {
            markSessionDetachedFromMissingFile(session, url: canonicalURL)
            return
        }

        let changed = observedRetainedFileVersionDiffers(observation, for: session)
        let hasConflict = registry.table[url: canonicalURL].pendingExternalText != nil || registry
            .table[url: canonicalURL].pendingExternalFileVersion != nil
        let isDetached = registry.table[url: canonicalURL].isDetached
        if !changed, !hasConflict, !isDetached {
            recordKnownSessionDiskText(observation.file.text, for: session, canonicalURL: canonicalURL)
            return
        }
        let isClean = isDetached ? isUneditedSinceCleanDetach(session, at: canonicalURL) : !session.isDirty
        guard isClean, !hasPendingEditorSource(for: session), session.version == sourceSnapshot.revision,
              adoptObservedRetainedFileVersion(observation, for: session),
              session.reset(
                  precomputedTextTransition: payload.textTransition,
                  url: canonicalURL, fileKind: observation.file.fileKind, isDirty: false
              )
        else {
            recordExternalChangeConflict(observation, for: session, canonicalURL: canonicalURL)
            return
        }
        notifyEditorFindExternalContentDidReplace(inWindowsShowing: session)
        clearExternalChangeConflict(at: canonicalURL)
        registry.setDetached(false, for: canonicalURL)
        registry.table[session: ObjectIdentifier(session)].cleanDetachedRecord = nil
        recordKnownSessionDiskText(observation.file.text, for: session, canonicalURL: canonicalURL)
        registry.sessionPolicy.updateDirtyState(for: canonicalURL, isDirty: false)
        for window in registry.connectedWindows where window.shownSession === session {
            window.missingFilePrompt = nil
            window.externalChangePrompt = nil
        }
        notifyWindowsAfterExternalContentReplacement(for: session)
        if isDetached { restoreRecoveryPrompt(for: session) }
    }

    private func clearAcceptedExternalResolution(
        _ application: PendingExternalReloadApplication, observation: ObservedRetainedFileVersion,
        session: DocumentSession
    ) {
        let id = ObjectIdentifier(session)
        let url = application.canonicalURL
        recordKnownSessionDiskText(observation.file.text, for: session, canonicalURL: url)
        clearExternalChangeConflict(at: url)
        registry.setDeferredExternalResolution(nil, for: url)
        registry.table[url: url].externalResolutionIntentCapture = nil
        registry.setDetached(false, for: url)
        registry.setIndeterminateWrite(nil, for: id)
        registry.table[session: id].indeterminateWriteContext = nil
        registry.setPendingExternalReloadApplication(nil, for: id)
        registry.setExternalReloadTask(nil, for: id)
        for window in allPromptWindows() where window.shownSession === session {
            if window.missingFilePrompt.map({ exactFileURLSpellingMatches($0.fileURL, url) }) == true {
                window.missingFilePrompt = nil
            }
            if window.indeterminateFileWriteReconciliationPrompt
                .map({ exactFileURLSpellingMatches($0.fileURL, url) }) == true
            {
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
        clearExternalChangePromptIfOwned(by: session, canonicalURL: url)
    }

    private func externalObservation(
        from payload: ExternalReloadApplicationPayload, location: WorkspaceFileSystemLocation,
        canonicalURL: URL, preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority?
    ) -> ObservedRetainedFileVersion? {
        guard let fileKind = FileKind(url: canonicalURL) else { return nil }
        return ObservedRetainedFileVersion(
            location: location, file: MarkdownFile(url: canonicalURL, text: payload.snapshot.text, fileKind: fileKind),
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

    /// Records a workspace watcher hop's accept/drop decision at the hop's own call site,
    /// the same site the hop forwards into `refreshWorkspaceAfterFileSystemChange`.
    func traceWorkspaceWatcherDelivery(
        dropReason: String?, watcher: WorkspaceEventWatcher?, fileID: StaticString, line: UInt
    ) {
        #if DEBUG
            let status = dropReason.map { "dropped reason=\($0)" } ?? "accepted"
            let hopID = watcher.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
            let installedID = workspaceRootContext.workspaceWatcher.map {
                String(describing: ObjectIdentifier($0))
            } ?? "nil"
            let stopped = watcher.map { String($0.isStopped) } ?? "nil"
            editorFindHost.traceReplaceBarAction(
                "watcherHop \(status) hop=\(hopID) installed=\(installedID) isStopped=\(stopped)",
                fileID: fileID, line: line
            )
        #endif
    }
}
