import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct WorkspaceSearchRefreshIntent: Equatable {
    let query: TextSearchQuery; let rootURL: URL; let rootExpectation: WorkspaceItemMutationExpectation
}

struct WorkspaceSearchEditRefresh {
    var delayNanoseconds: UInt64 = 500_000_000; var task: Task<Void, Never>?; var isPendingUntilSearchShows = false
    mutating func cancel() {
        task?.cancel(); task = nil; isPendingUntilSearchShows = false
    }
}

@MainActor
extension AppState {
    var canUseWorkspaceSearch: Bool {
        workspaceRootURL != nil
    }

    var isWorkspaceSearchReady: Bool {
        canUseWorkspaceSearch && workspaceRootContext.workspaceSnapshot != nil
            && workspaceRootContext.workspaceSearchRootAuthority.map(workspaceSearchAuthorityMatchesCurrentRoot) == true
    }

    var isWorkspaceSidebarHiddenInKeyWindow: Bool {
        windowState.workspaceSidebarHiddenWindows.allObjects.contains(where: isWorkspaceSearchFocusKeyWindow)
    }

    private func resetSearchState() {
        windowState.workspaceSearchState = .init(queryGeneration: windowState.workspaceSearchQueryGeneration)
    }

    func setWorkspaceSearchQuery(_ query: TextSearchQuery) {
        guard !query.pattern.isEmpty else { clearWorkspaceSearch(); return }
        if let intent = windowState.workspaceSearchRefreshIntent, !isWorkspaceSearchReady {
            cancelWorkspaceSearchTask(); cancelPendingWorkspaceSearchNavigationIfNeeded()
            windowState.workspaceSearchRefreshIntent = .init(
                query: query, rootURL: intent.rootURL, rootExpectation: intent.rootExpectation
            )
            resetSearchState(); return
        }
        windowState.workspaceSearchRefreshIntent = nil; startWorkspaceSearch(
            query,
            cancellingPendingEditorNavigation: true
        )
    }

    func clearWorkspaceSearch() {
        windowState.workspaceSearchRefreshIntent = nil; invalidateWorkspaceSearchForWorkspaceGenerationAdvance()
    }

    func teardownWorkspaceSearch() {
        clearWorkspaceSearch(); resetWorkspaceSearchUIState()
    }

    func restartActiveWorkspaceSearchWithFreshOverlays() {
        if let query = windowState.workspaceSearchState.activeQuery {
            startWorkspaceSearch(query, cancellingPendingEditorNavigation: false)
        }
    }

    func restartActiveWorkspaceSearchAfterRelevantEdit(in session: DocumentSession) {
        let ws = windowState
        guard ws.workspaceSearchState.activeQuery != nil,
              let root = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(root),
              registry.isShownByAnyWindow(session) || registry.isWarmSession(session) else { return }
        let unanchored: WorkspaceFileSystemLocation? =
            if case let .proven(proof)? = registry[session].unanchoredOwnershipProof {
                proof.installedWorkspaceLocation
            } else { nil }
        let retained = anchoredSessionFileBinding(for: session)?.location ?? unanchored
        guard retained?.rootAuthority == root, let fileURL = retained?.fileURL,
              !registry[fileURL].isDetached, FileKind(url: fileURL) == session.fileKind else { return }
        ws.workspaceSearchEditRefresh.task?.cancel(); ws.workspaceSearchEditRefresh.task = nil
        guard ws.workspaceSearchUI.mode == .search else {
            ws.workspaceSearchEditRefresh.isPendingUntilSearchShows = true; return
        }
        let delay = ws.workspaceSearchEditRefresh.delayNanoseconds
        ws.workspaceSearchEditRefresh.task = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            windowState.workspaceSearchEditRefresh.task = nil; restartActiveWorkspaceSearchWithFreshOverlays()
        }
    }

    func invalidateWorkspaceSearchForWorkspaceGenerationAdvance() {
        cancelWorkspaceSearchTask(); cancelPendingWorkspaceSearchNavigationIfNeeded(); resetSearchState()
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func startWorkspaceSearch(_ query: TextSearchQuery, cancellingPendingEditorNavigation: Bool) {
        let ws = windowState; cancelWorkspaceSearchTask()
        if cancellingPendingEditorNavigation { cancelPendingWorkspaceSearchNavigationIfNeeded() }
        guard workspaceRootContext.workspaceSnapshot != nil,
              let root = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(root) else { resetSearchState(); return }
        precondition(ws.workspaceSearchQueryGeneration < .max, "Workspace search query generation exhausted")
        ws.workspaceSearchQueryGeneration += 1; let gen = ws.workspaceSearchQueryGeneration
        let context = WorkspaceSearchContext(
            rootIdentity: root.canonicalRootURL.path(percentEncoded: false),
            workspaceGeneration: workspaceRootContext.workspaceGeneration, queryGeneration: gen
        )
        ws.workspaceSearchState = .init(
            activeQuery: query,
            queryGeneration: gen,
            activeContext: context,
            phase: .debouncing
        )
        let taskToken = UUID(), debounce = registry.workspaceSearchDebounceNanoseconds
        let provider = registry.workspaceSearchStreamProvider
        ws.workspaceSearchTaskToken = taskToken
        ws.workspaceSearchTask = Task { @MainActor [weak self] in
            let finish: (Bool) -> Void = { [weak self] cancelled in
                guard let self, windowState.workspaceSearchTaskToken == taskToken,
                      workspaceSearchContextsMatch(windowState.workspaceSearchState.activeContext, context)
                else { return }
                windowState.workspaceSearchTask = nil; windowState.workspaceSearchTaskToken = nil
                if !cancelled, windowState.workspaceSearchState.phase == .searching
                    || windowState.workspaceSearchState.phase == .debouncing
                { windowState.workspaceSearchState.phase = .serviceFailure(.unexpectedProducerFailure) }
            }
            if debounce > 0 { do { try await Task.sleep(nanoseconds: debounce) } catch { finish(true); return } }
            guard !Task.isCancelled, let self, let liveRoot = workspaceRootContext.workspaceSearchRootAuthority,
                  workspaceSearchAuthorityMatchesCurrentRoot(liveRoot) else { finish(Task.isCancelled); return }
            let dirtyOverlays: WorkspaceSearchOverlayCollection
            do { dirtyOverlays = try await workspaceSearchDirtyOverlays(rootAuthority: liveRoot) } catch {
                finish(Task.isCancelled || error is CancellationError); return
            }
            let st = windowState.workspaceSearchState
            guard !Task.isCancelled, windowState.workspaceSearchTaskToken == taskToken,
                  let active = st.activeQuery, ExactSourceText.matches(active.pattern, query.pattern),
                  active.caseSensitivity == query.caseSensitivity, active.wholeWord == query.wholeWord,
                  workspaceSearchContextsMatch(st.activeContext, context), isActiveWorkspaceSearchContext(context),
                  st.phase == .debouncing, workspaceRootContext.workspaceSearchRootAuthority == liveRoot,
                  workspaceSearchAuthorityMatchesCurrentRoot(liveRoot),
                  let snapshot = workspaceRootContext.workspaceSnapshot else { finish(Task.isCancelled); return }
            windowState.workspaceSearchState.phase = .searching
            let request = WorkspaceSearchRequest(
                rootAuthority: liveRoot, rootIdentity: context.rootIdentity, snapshot: snapshot,
                workspaceGeneration: context.workspaceGeneration, queryGeneration: context.queryGeneration,
                query: query, dirtyOverlays: dirtyOverlays, limits: registry.workspaceSearchLimits
            )
            let batcher = WorkspaceSearchEventBatcher { [weak self] batch in
                self?.applyWorkspaceSearchEvents(batch, expectedContext: context, taskToken: taskToken)
            }
            defer { batcher.cancel() }
            for await event in provider.events(for: request) {
                guard !Task.isCancelled else { break }
                batcher.enqueue(event)
            }
            if !Task.isCancelled { batcher.flushNow() }
            finish(Task.isCancelled)
        }
    }

    private func cancelWorkspaceSearchTask() {
        windowState.workspaceSearchEditRefresh.cancel(); windowState.workspaceSearchTask?.cancel()
        windowState.workspaceSearchTask = nil; windowState.workspaceSearchTaskToken = nil
    }

    func isActiveWorkspaceSearchContext(_ context: WorkspaceSearchContext) -> Bool {
        guard let root = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(root),
              workspaceSearchContextsMatch(windowState.workspaceSearchState.activeContext, context),
              windowState.workspaceSearchState.queryGeneration == context.queryGeneration,
              workspaceRootContext.workspaceGeneration == context.workspaceGeneration else { return false }
        return ExactSourceText.matches(root.canonicalRootURL.path(percentEncoded: false), context.rootIdentity)
    }

    func workspaceSearchContextsMatch(_ first: WorkspaceSearchContext?, _ second: WorkspaceSearchContext) -> Bool {
        first.map {
            ExactSourceText.matches($0.rootIdentity, second.rootIdentity)
                && $0.workspaceGeneration == second.workspaceGeneration && $0.queryGeneration == second.queryGeneration
        } ?? false
    }

    func workspaceSearchAuthorityMatchesCurrentRoot(_ rootAuthority: WorkspaceFileSystemRootAuthority) -> Bool {
        workspaceRootURL?.matchesPath(rootAuthority.originalRootURL) == true
            && workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
            && workspaceRootContext.workspaceSearchRootAuthority == rootAuthority
    }

    func selectWorkspaceSidebarMode(_ mode: WorkspaceSidebarMode) {
        guard mode != .search || canUseWorkspaceSearch, windowState.workspaceSearchUI.mode != mode else { return }
        windowState.workspaceSearchUI.mode = mode; resumeEditDrivenWorkspaceSearchRefreshIfNeeded()
    }

    func focusWorkspaceSearch() {
        guard canUseWorkspaceSearch else { return }
        advanceEditorReplaceAuthorityGeneration()
        var ui = windowState.workspaceSearchUI; ui.mode = .search; ui.focusRequestID &+= 1
        windowState.workspaceSearchUI = ui; resumeEditDrivenWorkspaceSearchRefreshIfNeeded()
        supersedePendingEditorFindFocus()
    }

    func toggleWorkspaceSearch() {
        guard canUseWorkspaceSearch else { return }
        if windowState.workspaceSearchUI.mode == .search, !isWorkspaceSidebarHiddenInKeyWindow {
            selectWorkspaceSidebarMode(.files)
        } else { focusWorkspaceSearch() }
    }

    func setWorkspaceSidebarHidden(_ isHidden: Bool, in window: NSWindow) {
        if isHidden { windowState.workspaceSidebarHiddenWindows.add(window) } else {
            windowState.workspaceSidebarHiddenWindows.remove(window)
        }
    }

    func markWorkspaceSearchFocusApplied(_ requestID: UInt64) {
        let ui = windowState.workspaceSearchUI
        if requestID == ui.focusRequestID, WorkspaceSearchFocusArbitration.shouldApplyFocus(
            requestID: requestID, appliedID: ui.focusAppliedID, supersededID: ui.focusSupersededID, isKeyWindow: true
        ) { windowState.workspaceSearchUI.focusAppliedID = requestID }
    }

    func supersedeWorkspaceSearchFocusRequest(_ requestID: UInt64) {
        let ui = windowState.workspaceSearchUI
        if requestID == ui.focusRequestID, requestID > ui.focusAppliedID, requestID > ui.focusSupersededID {
            windowState.workspaceSearchUI.focusSupersededID = requestID
        }
    }

    func isWorkspaceSearchFocusKeyWindow(_ window: NSWindow?) -> Bool {
        window.map { windowState.workspaceSearchFocusKeyWindowCheck?($0) ?? $0.isKeyWindow } ?? false
    }

    func refreshWorkspaceSearchFocusKeyRouting() {
        windowState.workspaceSearchFocusKeyEpoch &+= 1
    }

    func updateWorkspaceSearchQueryText(_ text: String) {
        windowState.workspaceSearchUI.queryText = text; publishWorkspaceSearchQueryFromUI()
    }

    func setWorkspaceSearchMatchCase(_ matchCase: Bool) {
        if windowState.workspaceSearchUI.matchCase != matchCase {
            windowState.workspaceSearchUI.matchCase = matchCase; publishWorkspaceSearchQueryFromUI()
        }
    }

    func setWorkspaceSearchWholeWord(_ wholeWord: Bool) {
        if windowState.workspaceSearchUI.wholeWord != wholeWord {
            windowState.workspaceSearchUI.wholeWord = wholeWord; publishWorkspaceSearchQueryFromUI()
        }
    }

    func publishWorkspaceSearchQueryFromUI() {
        let ws = windowState
        guard !ws.workspaceSearchUI.queryText.isEmpty, canUseWorkspaceSearch else {
            if ws.workspaceSearchUI
                .pendingResumeGeneration != nil { ws.workspaceSearchUI.pendingResumeGeneration = nil }
            clearWorkspaceSearch(); return
        }
        guard isWorkspaceSearchReady else {
            ws.workspaceSearchUI.pendingResumeGeneration = workspaceRootContext.workspaceGeneration; return
        }
        if ws.workspaceSearchUI.pendingResumeGeneration != nil { ws.workspaceSearchUI.pendingResumeGeneration = nil }
        setWorkspaceSearchQuery(ws.workspaceSearchUI.makeTextSearchQuery())
    }

    func resumePendingWorkspaceSearchFromUIIfNeeded() {
        guard let pending = windowState.workspaceSearchUI.pendingResumeGeneration,
              isWorkspaceSearchReady else { return }
        windowState.workspaceSearchUI.pendingResumeGeneration = nil
        if pending == workspaceRootContext.workspaceGeneration, !windowState.workspaceSearchUI.queryText.isEmpty {
            setWorkspaceSearchQuery(windowState.workspaceSearchUI.makeTextSearchQuery())
        }
    }

    func rebindPendingWorkspaceSearchUIResumeAfterGenerationAdvance() {
        guard windowState.workspaceSearchUI.pendingResumeGeneration != nil else { return }
        windowState.workspaceSearchUI.pendingResumeGeneration =
            windowState.workspaceSearchUI.queryText.isEmpty ? nil : workspaceRootContext.workspaceGeneration
    }

    func resetWorkspaceSearchUIState() {
        let req = windowState.workspaceSearchUI.focusRequestID
        windowState.workspaceSearchUI = .init(focusRequestID: req, focusAppliedID: req, pendingResumeGeneration: nil)
    }

    private func resumeEditDrivenWorkspaceSearchRefreshIfNeeded() {
        guard windowState.workspaceSearchUI.mode == .search,
              windowState.workspaceSearchEditRefresh.isPendingUntilSearchShows else { return }
        windowState.workspaceSearchEditRefresh.isPendingUntilSearchShows = false
        restartActiveWorkspaceSearchWithFreshOverlays()
    }
}

@MainActor
private final class WorkspaceSearchEventBatcher {
    private var pending: [WorkspaceSearchEvent] = [], flushTask: Task<Void, Never>?, deliveredFirst = false
    private let onFlush: @MainActor ([WorkspaceSearchEvent]) -> Void
    init(onFlush: @escaping @MainActor ([WorkspaceSearchEvent]) -> Void) {
        self.onFlush = onFlush
    }

    func enqueue(_ event: WorkspaceSearchEvent) {
        pending.append(event)
        switch event {
        case .completed, .failed, .validationFailure: flushNow()
        case .fileResult where !deliveredFirst: deliveredFirst = true; flushNow()
        case .fileResult, .skippedFile, .progress:
            guard flushTask == nil else { return }
            flushTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 33_000_000) } catch { return }
                if !Task.isCancelled { self?.flushNow() }
            }
        }
    }

    func flushNow() {
        flushTask?.cancel(); flushTask = nil; guard !pending.isEmpty else { return }
        let batch = pending; pending.removeAll(keepingCapacity: true); onFlush(batch)
    }

    func cancel() {
        flushTask?.cancel(); flushTask = nil; pending.removeAll(keepingCapacity: false)
    }
}
