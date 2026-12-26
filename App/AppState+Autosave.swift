import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    @discardableResult
    func flushAutosaveIfNeeded() -> Set<ObjectIdentifier> {
        var sessions = registry.sessions(from: [.windowDocuments, .warmCache, .retired])
        sessions.sort { first, second in
            let firstURL = first.fileURL?.absoluteString ?? ""
            let secondURL = second.fileURL?.absoluteString ?? ""
            return firstURL.utf8.lexicographicallyPrecedes(secondURL.utf8)
        }

        var failedSessions: Set<ObjectIdentifier> = []
        for session in sessions where session.isDirty && canAutosave(session: session) {
            do {
                try save(session: session)
            } catch {
                failedSessions.insert(ObjectIdentifier(session))
                present(error, title: "Could Not Save Changes", for: session)
            }
        }
        return failedSessions
    }

    func scheduleAutosave() {
        let session = shownSession
        // The shared foreground task belongs to the home façade. Other windows use the
        // per-session background task so they cannot cancel the home document's timer.
        guard KeyWindowRouter.shared.isHome(self) else {
            scheduleBackgroundAutosave(for: session)
            return
        }
        cancelBackgroundAutosave(for: session)
        autosaveTask?.cancel()
        guard canAutosaveCurrentDocument else { return }

        let delayNanoseconds = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        autosaveTask = Task { @MainActor [weak self, weak session] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
                guard !Task.isCancelled, let self, let session,
                      shownSession === session
                else {
                    return
                }
                let prepared = await PreparedAutosave.prepare(for: session)
                guard !Task.isCancelled, shownSession === session else { return }
                autosaveTask = nil
                guard session.isDirty, canAutosave(session: session) else { return }
                do {
                    try save(session: session, preparedAutosave: prepared)
                } catch {
                    present(error, title: "Autosave Failed")
                }
            } catch {
                return
            }
        }
    }

    func scheduleAutosave(for session: DocumentSession) {
        guard session === shownSession, KeyWindowRouter.shared.isHome(self) else {
            scheduleBackgroundAutosave(for: session)
            return
        }
        scheduleAutosave()
    }

    func moveCurrentAutosaveToBackground(for session: DocumentSession) {
        guard session === shownSession else { return }
        guard KeyWindowRouter.shared.isHome(self) else {
            guard session.isDirty, sessionAutosaveTasks[ObjectIdentifier(session)] == nil else {
                return
            }
            scheduleBackgroundAutosave(for: session)
            return
        }
        let shouldReschedule = autosaveTask != nil && session.isDirty
        autosaveTask?.cancel()
        autosaveTask = nil
        guard shouldReschedule else { return }
        scheduleBackgroundAutosave(for: session)
    }

    private func scheduleBackgroundAutosave(for session: DocumentSession) {
        cancelBackgroundAutosave(for: session)
        guard session.isDirty, canAutosave(session: session) else { return }

        let sessionIdentity = ObjectIdentifier(session)
        let token = UUID()
        let delayNanoseconds = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        let task = Task { @MainActor [weak self, registry, weak session] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }
            // The scheduling window may have closed. The session outlives it in the registry,
            // so a surviving façade (including a closed owner still alive in the app) saves it.
            guard let session,
                  !Task.isCancelled,
                  registry.sessionAutosaveTasks[sessionIdentity]?.token == token
            else {
                return
            }

            let prepared = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, registry.sessionAutosaveTasks[sessionIdentity]?.token == token else { return }
            registry.sessionAutosaveTasks[sessionIdentity] = nil
            let survivingFacade = self
                ?? KeyWindowRouter.shared.home(for: registry)
                ?? KeyWindowRouter.shared.closedOwner(for: registry)
                ?? WorkspaceSceneReopener.shared.knownOwner.flatMap { $0.registry === registry ? $0 : nil }
            guard let facade = survivingFacade,
                  session.isDirty, facade.canAutosave(session: session) else { return }
            do {
                try facade.save(session: session, preparedAutosave: prepared)
            } catch {
                facade.present(error, title: "Autosave Failed", for: session)
            }
        }
        sessionAutosaveTasks[sessionIdentity] = SessionBackgroundTask(token: token, task: task)
    }

    /// Any window may cancel: the shared foreground task always belongs to the home façade's
    /// document, which a sibling's watcher or reload can be acting on.
    func cancelAutosave(for session: DocumentSession) {
        let home = KeyWindowRouter.shared.home(for: registry) ?? self
        if home.shownSession === session || shownSession === session {
            autosaveTask?.cancel()
            autosaveTask = nil
        }
        cancelBackgroundAutosave(for: session)
    }

    func cancelBackgroundAutosave(for session: DocumentSession) {
        let sessionIdentity = ObjectIdentifier(session)
        sessionAutosaveTasks[sessionIdentity]?.task.cancel()
        sessionAutosaveTasks[sessionIdentity] = nil
    }

    private var canAutosaveCurrentDocument: Bool {
        canAutosave(session: shownSession)
    }

    func canAutosave(session: DocumentSession) -> Bool {
        guard let url = sessionStateURL(for: session) else { return false }
        let sessionIdentity = ObjectIdentifier(session)
        guard !hasWorkspaceMutationRecoveryLoadFailure,
              !registry.saveAsPanelSessions.contains(sessionIdentity),
              indeterminateSessionWrites[sessionIdentity] == nil,
              !workspaceMutationWriteFences.contains(sessionIdentity),
              !indeterminateWorkspaceMutationSessions.contains(sessionIdentity)
        else {
            return false
        }
        guard registry.isShownByAnyWindow(session) || registry.isWarmSession(session, at: url)
            || isRetiredEditorSession(session)
        else {
            return false
        }
        return !detachedSessionURLs.contains(url) &&
            !hasPendingEditorSource(for: session) &&
            externalReloadTasks[sessionIdentity] == nil &&
            externalDiskInspectionTasks[sessionIdentity] == nil &&
            pendingExternalTexts[url] == nil &&
            pendingExternalFileVersions[url] == nil &&
            !isSaveBlockedByWindowPrompt(at: url)
    }

    /// Whether any connected window's external-change or missing-file prompt names `url`.
    /// A prompt blocks that file's save and autosave from every window (§3.4 I3).
    func isSaveBlockedByWindowPrompt(at url: URL) -> Bool {
        registry.connectedWindows.contains { window in
            window.saveBlockingPromptURLs.contains { exactFileURLSpellingMatches($0, url) }
        }
    }
}

@MainActor
struct PreparedAutosave {
    private let sessionIdentity: ObjectIdentifier
    private let version: Int
    private let content: WorkspacePreparedMarkdownSave

    static func prepare(for session: DocumentSession) async -> Self? {
        let text = session.text
        guard session.isDirty, text.utf8.count >= 512 * 1024 else { return nil }
        let saved = session.savedText
        let version = session.version
        let content = await Task.detached(priority: .utility) {
            WorkspacePreparedMarkdownSave(text: text, previousText: saved)
        }.value
        return Self(sessionIdentity: ObjectIdentifier(session), version: version, content: content)
    }

    func content(for session: DocumentSession) -> WorkspacePreparedMarkdownSave? {
        sessionIdentity == ObjectIdentifier(session) && version == session.version ? content : nil
    }
}

struct SessionBackgroundTask {
    let token: UUID
    let task: Task<Void, Never>
}
