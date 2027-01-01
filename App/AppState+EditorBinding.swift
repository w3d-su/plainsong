import EditorKit
import Foundation
import MarkdownCore
import SwiftUI

struct AppEditorDocumentBinding {
    let id: EditorDocumentBindingID
    let text: Binding<String>
    let onLifecycle: (EditorDocumentBindingLifecycleEvent) -> Void
    let sourceContract: EditorDocumentSourceContract
}

@MainActor
extension AppState {
    var editorInstallationWindows: [EditorDocumentBindingInstallation: RegisteredWindowState] {
        get { registry.editorInstallationWindows }
        _modify { yield &registry.editorInstallationWindows }
    }

    var supersededEditorWriterInstallations: Set<EditorDocumentBindingInstallation> {
        get { registry.supersededEditorWriterInstallations }
        _modify { yield &registry.supersededEditorWriterInstallations }
    }

    // swiftlint:disable:next function_body_length
    func editorDocumentBinding(for session: DocumentSession) -> AppEditorDocumentBinding {
        let id = ObjectIdentifier(session)
        let bindingID: EditorDocumentBindingID
        if let existing = registeredEditorDocumentBindingID(for: session) {
            bindingID = existing
        } else {
            if let staleID = registry.table[session: id]
                .bindingID { registry.editorDocumentBindingSessions[staleID] = nil }
            bindingID = EditorDocumentBindingID()
            registry.table[session: id].bindingID = bindingID
            registry.editorDocumentBindingSessions[bindingID] = session
        }

        let lifecycle: (EditorDocumentBindingLifecycleEvent) -> Void = { [weak self, weak session] event in
            guard let self, let session else { return }
            handleEditorDocumentBindingLifecycle(event, session: session, bindingID: bindingID)
        }
        let sourceContract = EditorDocumentSourceContract(
            bindingID: bindingID,
            snapshot: { [weak session] in
                session.map { EditorDocumentSourceSnapshot(source: $0.text, revision: $0.version) }
                    ?? EditorDocumentSourceSnapshot(source: "", revision: -1)
            },
            lifecycle: lifecycle,
            writer: { [weak self, weak session] event in
                guard let self, let session else { return .rejected(EditorDocumentSourceSnapshot(
                    source: "",
                    revision: -1
                )) }
                return handleEditorDocumentWriter(event, session: session, bindingID: bindingID)
            },
            pendingSource: { [weak self, weak session] event in
                guard let self, let session else { return }
                handleEditorPendingSource(event, session: session, bindingID: bindingID)
            },
            publish: { [weak self, weak session] publication in
                guard let self, let session else { return .rejected(EditorDocumentSourceSnapshot(
                    source: "",
                    revision: -1
                )) }
                return publishEditorDocumentSource(publication, session: session, bindingID: bindingID)
            },
            recordFullSourceComparison: { [weak self] kind in
                self?.registry.editorDocumentSourceFullComparisonCounts[kind, default: 0] += 1
            },
            registerSourceSynchronizer: { [weak self, weak session] installation, sync in
                guard let self, let session else { return }
                registerEditorDocumentSourceSynchronizer(
                    sync,
                    installation: installation,
                    session: session,
                    expectedBindingID: bindingID
                )
            },
            unregisterSourceSynchronizer: { [weak self, weak session] installation in
                guard let self, let session else { return }
                unregisterEditorDocumentSourceSynchronizer(installation: installation, session: session)
            }
        )
        return AppEditorDocumentBinding(
            id: bindingID, text: Binding(get: { session.text }, set: { _ in }),
            onLifecycle: lifecycle, sourceContract: sourceContract
        )
    }

    func publishEditorDocumentSource(
        _ publication: EditorDocumentSourcePublication, session: DocumentSession, bindingID: EditorDocumentBindingID
    ) -> EditorDocumentSourcePublicationResult {
        let current = EditorDocumentSourceSnapshot(source: session.text, revision: session.version)
        guard publication.installation.bindingID == bindingID,
              registry.editorBindingInstallations[publication.installation] === session,
              registry.table[session: ObjectIdentifier(session)].writerInstallation == publication.installation,
              isAuthorizedEditorDocumentBinding(publication.installation, session: session),
              canPublishEditorSourceDuringExternalResolution(publication.installation, session: session),
              publication.base.revision <= session.version
        else { return .rejected(current) }

        let reconciled: Bool
        if publication.base.revision == session.version {
            reconciled = false
            applyAuthorizedEditorText(publication.source, to: session)
        } else {
            registry.editorDocumentSourceFullComparisonCounts[.applicationSource, default: 0] += 1
            guard let merged = ExactSourceText.reconciling(
                base: publication.base.source, current: session.text, proposed: publication.source
            ) else { return .rejected(current) }
            reconciled = true
            if !ExactSourceText.matches(merged, session.text) { applyDocumentText(merged, to: session) }
        }
        return .accepted(
            EditorDocumentSourceSnapshot(source: session.text, revision: session.version),
            sourceWasReconciled: reconciled
        )
    }

    func handleEditorDocumentBindingLifecycle(
        _ event: EditorDocumentBindingLifecycleEvent, session: DocumentSession, bindingID: EditorDocumentBindingID
    ) {
        switch event {
        case let .installed(inst): installEditorDocumentBinding(inst, session: session, expectedBindingID: bindingID)
        case let .revoked(inst): revokeEditorDocumentBinding(inst, session: session, expectedBindingID: bindingID)
        }
    }

    func handleEditorDocumentWriter(
        _ event: EditorDocumentWriterEvent, session: DocumentSession, bindingID: EditorDocumentBindingID
    ) -> EditorDocumentWriterEventResult {
        switch event {
        case let .activate(inst, base):
            activateEditorDocumentWriter(inst, baseSnapshot: base, session: session, expectedBindingID: bindingID)
        case let .release(inst):
            releaseEditorDocumentWriter(inst, session: session, expectedBindingID: bindingID)
                ? .released
                : .releaseRejected
        }
    }

    func handleEditorPendingSource(
        _ event: EditorDocumentPendingSourceEvent, session: DocumentSession, bindingID: EditorDocumentBindingID
    ) {
        switch event {
        case let .began(inst): beginEditorPendingSource(inst, session: session, expectedBindingID: bindingID)
        case let .synchronized(inst), let .abandoned(inst): endEditorPendingSource(
                inst,
                session: session,
                expectedBindingID: bindingID
            )
        }
    }

    func isManagedEditorSession(_ session: DocumentSession) -> Bool {
        // A missing current document remains an App-owned recovery surface: native
        // input may continue changing its in-memory source even though every disk
        // write stays fenced. Non-current detached sessions still require an exact
        // retirement lease before an editor installation can publish.
        if registry.isShownByAnyWindow(session) { return true }
        guard let url = sessionStateURL(for: session), !registry.table[url: url].isDetached else { return false }
        return registry.isWarmSession(session, at: url)
    }

    func removeEditorDocumentBindingRegistration(for session: DocumentSession) {
        if let id = registeredEditorDocumentBindingID(for: session) {
            removeEditorDocumentBindingRegistration(for: session, bindingID: id)
        }
    }

    func removeEditorDocumentBindingRegistration(for session: DocumentSession, bindingID: EditorDocumentBindingID) {
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].bindingID == bindingID,
              registry.editorDocumentBindingSessions[bindingID] === session else { return }
        registry.table[session: id].bindingID = nil
        registry.editorDocumentBindingSessions[bindingID] = nil
        registry.editorDocumentSourceSynchronizers = registry.editorDocumentSourceSynchronizers.filter {
            $0.key.bindingID != bindingID
        }
        releaseUnreferencedSessionOwnership(for: session)
    }

    func isRetiredEditorSession(_ session: DocumentSession) -> Bool {
        registry.table.urls.values.contains { $0.retiredSession?.session === session }
    }

    func finishRetiredEditorDocumentSessionIfPossible(for session: DocumentSession) {
        if let url = retiredCanonicalURL(for: session) { finishRetiredEditorDocumentSessionIfPossible(url) }
    }

    func liveEditorDocumentBindingInstallations(for session: DocumentSession)
        -> Set<EditorDocumentBindingInstallation>
    {
        Set(registry.editorBindingInstallations.compactMap { $0.value === session ? $0.key : nil })
    }

    func isEditorDocumentBindingInstalled(_ bindingID: EditorDocumentBindingID, session: DocumentSession) -> Bool {
        registry.editorBindingInstallations.contains { $0.value === session && $0.key.bindingID == bindingID }
    }

    func hasPendingEditorSource(for session: DocumentSession) -> Bool {
        registry.pendingEditorSourceInstallations.values.contains { $0 === session }
    }

    func registerEditorDocumentSourceSynchronizer(
        _ synchronizer: @escaping EditorDocumentSourceSynchronizer,
        installation: EditorDocumentBindingInstallation, session: DocumentSession,
        expectedBindingID: EditorDocumentBindingID
    ) {
        guard installation.bindingID == expectedBindingID,
              registry.editorBindingInstallations[installation] === session,
              isRegisteredEditorDocumentBinding(expectedBindingID, session: session)
        else { return }
        registry.editorDocumentSourceSynchronizers[installation] = synchronizer
        synchronizePendingExternalReloadIfPossible(for: session)
    }

    func unregisterEditorDocumentSourceSynchronizer(
        installation: EditorDocumentBindingInstallation,
        session: DocumentSession
    ) {
        guard registry.editorBindingInstallations[installation] === session else { return }
        registry.editorDocumentSourceSynchronizers[installation] = nil
        synchronizePendingExternalReloadIfPossible(for: session)
    }

    /// Adoption, installation, and teardown only. Publication still checks the one
    /// registry writer in O(1); no window enumeration is added to a keystroke.
    func transferEditorWriterForAdoption(of session: DocumentSession) {
        let id = ObjectIdentifier(session)
        var ownLive: [EditorDocumentBindingInstallation] = []
        for (installation, owner) in registry.editorBindingInstallations where owner === session {
            guard let ownerWindow = editorInstallationWindows[installation]?.window else { continue }
            if ownerWindow === windowState {
                ownLive.append(installation)
            } else {
                supersededEditorWriterInstallations.insert(installation)
                if registry.table[session: id]
                    .writerInstallation == installation { registry.table[session: id].writerInstallation = nil }
            }
        }
        for installation in ownLive {
            supersededEditorWriterInstallations.remove(installation)
        }
        if registry.table[session: id].writerInstallation == nil,
           ownLive.count == 1 { registry.table[session: id].writerInstallation = ownLive[0] }
    }

    /// A released writer can reactivate or retry a stale revision until its binding
    /// is revoked. Restore an earlier window only after the last eligible binding leaves.
    func restoreShownWriterIfUnowned(_ session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].writerInstallation == nil else { return }
        let installed = registry.editorBindingInstallations.filter { $0.value === session }
        guard installed.keys.allSatisfy(supersededEditorWriterInstallations.contains) else { return }
        let shown = installed.compactMap { installation, _ -> (EditorDocumentBindingInstallation, ObjectIdentifier)? in
            guard let window = editorInstallationWindows[installation]?.window,
                  window.shownSession === session else { return nil }
            return (installation, ObjectIdentifier(window))
        }
        guard Set(shown.map(\.1)).count == 1, let installation = shown.first?.0 else { return }
        for (candidate, _) in shown {
            supersededEditorWriterInstallations.remove(candidate)
        }
        registry.table[session: id].writerInstallation = installation
        assertSingleCrossWindowEditorInstallation(for: session)
    }

    func assertSingleCrossWindowEditorInstallation(for session: DocumentSession) {
        #if DEBUG
            var windows: Set<ObjectIdentifier> = []
            for (installation, owner) in registry.editorBindingInstallations where owner === session {
                guard !supersededEditorWriterInstallations.contains(installation),
                      let window = editorInstallationWindows[installation]?.window
                else { continue }
                windows.insert(ObjectIdentifier(window))
            }
            if windows.count > 1 {
                assertionFailure("A session has non-superseded editor installations in \(windows.count) windows")
            }
        #endif
    }
}
