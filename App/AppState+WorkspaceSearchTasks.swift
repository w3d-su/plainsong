import Foundation
import MarkdownCore
import WorkspaceKit

struct WorkspaceSearchRefreshIntent: Equatable {
    let query: TextSearchQuery
    let rootURL: URL
    let rootExpectation: WorkspaceItemMutationExpectation
}

@MainActor
extension AppState {
    func setWorkspaceSearchQuery(_ query: TextSearchQuery) {
        guard !query.pattern.isEmpty else {
            clearWorkspaceSearch()
            return
        }
        if let intent = windowState.workspaceSearchRefreshIntent, !isWorkspaceSearchReady {
            cancelWorkspaceSearchTask()
            cancelPendingWorkspaceSearchNavigationIfNeeded()
            windowState.workspaceSearchRefreshIntent = WorkspaceSearchRefreshIntent(
                query: query, rootURL: intent.rootURL, rootExpectation: intent.rootExpectation
            )
            windowState.workspaceSearchState =
                WorkspaceSearchState(queryGeneration: windowState.workspaceSearchQueryGeneration)
            return
        }
        windowState.workspaceSearchRefreshIntent = nil
        startWorkspaceSearch(query, cancellingPendingEditorNavigation: true)
    }

    func clearWorkspaceSearch() {
        windowState.workspaceSearchRefreshIntent = nil
        cancelWorkspaceSearchTask()
        cancelPendingWorkspaceSearchNavigationIfNeeded()
        windowState.workspaceSearchState =
            WorkspaceSearchState(queryGeneration: windowState.workspaceSearchQueryGeneration)
    }

    func teardownWorkspaceSearch() {
        clearWorkspaceSearch()
        resetWorkspaceSearchUIState()
    }

    func restartActiveWorkspaceSearchWithFreshOverlays() {
        guard let query = windowState.workspaceSearchState.activeQuery else { return }
        startWorkspaceSearch(query, cancellingPendingEditorNavigation: false)
    }

    func restartActiveWorkspaceSearchAfterRelevantEdit(in session: DocumentSession) {
        guard windowState.workspaceSearchState.activeQuery != nil,
              let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              registry.isShownByAnyWindow(session) || registry.isWarmSession(session)
        else { return }
        let unanchoredLoc: WorkspaceFileSystemLocation? =
            if case let .proven(proof)? = registry.table[session: ObjectIdentifier(session)].unanchoredOwnershipProof {
                proof.installedWorkspaceLocation
            } else { nil }
        let retained = anchoredSessionFileBinding(for: session)?.location ?? unanchoredLoc
        guard retained?.rootAuthority == rootAuthority,
              let fileURL = retained?.fileURL,
              !registry.table[url: fileURL].isDetached,
              FileKind(url: fileURL) == session.fileKind
        else { return }
        scheduleEditDrivenWorkspaceSearchRefresh()
    }

    func invalidateWorkspaceSearchForWorkspaceGenerationAdvance() {
        cancelWorkspaceSearchTask()
        cancelPendingWorkspaceSearchNavigationIfNeeded()
        windowState.workspaceSearchState =
            WorkspaceSearchState(queryGeneration: windowState.workspaceSearchQueryGeneration)
    }

    func startWorkspaceSearch(_ query: TextSearchQuery, cancellingPendingEditorNavigation: Bool) {
        cancelWorkspaceSearchTask()
        if cancellingPendingEditorNavigation { cancelPendingWorkspaceSearchNavigationIfNeeded() }
        guard workspaceRootContext.workspaceSnapshot != nil,
              let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority)
        else {
            windowState.workspaceSearchState =
                WorkspaceSearchState(queryGeneration: windowState.workspaceSearchQueryGeneration)
            return
        }
        let context = beginWorkspaceSearch(query: query, rootAuthority: rootAuthority)
        installWorkspaceSearchTask(query: query, context: context)
    }

    func beginWorkspaceSearch(
        query: TextSearchQuery, rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> WorkspaceSearchContext {
        let queryGeneration = advanceWorkspaceSearchQueryGeneration()
        let context = WorkspaceSearchContext(
            rootIdentity: Self.workspaceSearchRootIdentity(for: rootAuthority),
            workspaceGeneration: workspaceRootContext.workspaceGeneration, queryGeneration: queryGeneration
        )
        windowState.workspaceSearchState = WorkspaceSearchState(
            activeQuery: query, queryGeneration: queryGeneration, activeContext: context, phase: .debouncing
        )
        return context
    }

    func installWorkspaceSearchTask(query: TextSearchQuery, context: WorkspaceSearchContext) {
        let taskToken = UUID()
        windowState.workspaceSearchTaskToken = taskToken
        let debounce = registry.workspaceSearchDebounceNanoseconds
        let provider = registry.workspaceSearchStreamProvider

        windowState.workspaceSearchTask = Task { @MainActor [weak self] in
            guard await Self.waitForWorkspaceSearchDebounce(debounce) else {
                self?.finishWorkspaceSearchTask(token: taskToken, context: context, wasCancelled: true)
                return
            }
            guard !Task.isCancelled, let rootAuthority = self?.workspaceRootContext.workspaceSearchRootAuthority,
                  self?.workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority) == true
            else {
                self?.finishWorkspaceSearchTask(token: taskToken, context: context, wasCancelled: Task.isCancelled)
                return
            }
            let dirtyOverlays: WorkspaceSearchOverlayCollection
            do {
                guard let overlays = try await self?.workspaceSearchDirtyOverlays(rootAuthority: rootAuthority)
                else { throw CancellationError() }
                dirtyOverlays = overlays
            } catch {
                self?.failWorkspaceSearchPreparation(
                    context: context, taskToken: taskToken, wasCancelled: Task.isCancelled || error is CancellationError
                )
                return
            }
            guard !Task.isCancelled,
                  let request = self?.prepareWorkspaceSearchRequest(
                      query: query, context: context, taskToken: taskToken,
                      rootAuthority: rootAuthority, dirtyOverlays: dirtyOverlays
                  )
            else {
                self?.finishWorkspaceSearchTask(token: taskToken, context: context, wasCancelled: Task.isCancelled)
                return
            }
            let batcher = WorkspaceSearchEventBatcher { [weak self] batch in
                self?.applyWorkspaceSearchEvents(batch, expectedContext: context, taskToken: taskToken)
            }
            defer { batcher.cancel() }
            for await event in provider.events(for: request) {
                guard !Task.isCancelled else { break }
                batcher.enqueue(event)
            }
            if !Task.isCancelled { batcher.flushNow() }
            self?.finishWorkspaceSearchTask(token: taskToken, context: context, wasCancelled: Task.isCancelled)
        }
    }

    static func waitForWorkspaceSearchDebounce(_ nanoseconds: UInt64) async -> Bool {
        guard nanoseconds > 0 else { return !Task.isCancelled }
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
            return !Task.isCancelled
        } catch { return false }
    }

    func prepareWorkspaceSearchRequest(
        query: TextSearchQuery, context: WorkspaceSearchContext, taskToken: UUID,
        rootAuthority: WorkspaceFileSystemRootAuthority, dirtyOverlays: WorkspaceSearchOverlayCollection
    ) -> WorkspaceSearchRequest? {
        guard windowState.workspaceSearchTaskToken == taskToken,
              workspaceSearchQueriesMatch(windowState.workspaceSearchState.activeQuery, query),
              workspaceSearchContextsMatch(windowState.workspaceSearchState.activeContext, context),
              isActiveWorkspaceSearchContext(context),
              windowState.workspaceSearchState.phase == .debouncing,
              workspaceRootContext.workspaceSearchRootAuthority == rootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              let snapshot = workspaceRootContext.workspaceSnapshot
        else { return nil }
        windowState.workspaceSearchState.phase = .searching
        return WorkspaceSearchRequest(
            rootAuthority: rootAuthority, rootIdentity: context.rootIdentity, snapshot: snapshot,
            workspaceGeneration: context.workspaceGeneration, queryGeneration: context.queryGeneration,
            query: query, dirtyOverlays: dirtyOverlays, limits: registry.workspaceSearchLimits
        )
    }

    func failWorkspaceSearchPreparation(context: WorkspaceSearchContext, taskToken: UUID, wasCancelled: Bool) {
        guard windowState.workspaceSearchTaskToken == taskToken,
              workspaceSearchContextsMatch(windowState.workspaceSearchState.activeContext, context)
        else { return }
        if !wasCancelled, windowState.workspaceSearchState.phase == .debouncing {
            windowState.workspaceSearchState.phase = .serviceFailure(.unexpectedProducerFailure)
        }
        finishWorkspaceSearchTask(token: taskToken, context: context, wasCancelled: wasCancelled)
    }

    func finishWorkspaceSearchTask(token: UUID, context: WorkspaceSearchContext, wasCancelled: Bool) {
        guard windowState.workspaceSearchTaskToken == token,
              workspaceSearchContextsMatch(windowState.workspaceSearchState.activeContext, context)
        else { return }
        windowState.workspaceSearchTask = nil
        windowState.workspaceSearchTaskToken = nil
        if !wasCancelled,
           windowState.workspaceSearchState.phase == .searching || windowState.workspaceSearchState.phase == .debouncing
        {
            windowState.workspaceSearchState.phase = .serviceFailure(.unexpectedProducerFailure)
        }
    }

    /// Also drops a waiting edit-driven refresh: every caller ends the current search (a new
    /// query, a clear, a workspace-generation advance), so the refresh has nothing to refresh.
    func cancelWorkspaceSearchTask() {
        windowState.workspaceSearchEditRefresh.cancel()
        windowState.workspaceSearchTask?.cancel()
        windowState.workspaceSearchTask = nil
        windowState.workspaceSearchTaskToken = nil
    }

    func advanceWorkspaceSearchQueryGeneration() -> UInt64 {
        precondition(windowState.workspaceSearchQueryGeneration < .max, "Workspace search query generation exhausted")
        windowState.workspaceSearchQueryGeneration += 1
        return windowState.workspaceSearchQueryGeneration
    }

    func isActiveWorkspaceSearchContext(_ context: WorkspaceSearchContext) -> Bool {
        guard let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              workspaceSearchContextsMatch(windowState.workspaceSearchState.activeContext, context),
              windowState.workspaceSearchState.queryGeneration == context.queryGeneration,
              workspaceRootContext.workspaceGeneration == context.workspaceGeneration,
              ExactSourceText.matches(Self.workspaceSearchRootIdentity(for: rootAuthority), context.rootIdentity)
        else { return false }
        return true
    }

    func workspaceSearchContextsMatch(_ first: WorkspaceSearchContext?, _ second: WorkspaceSearchContext) -> Bool {
        guard let first else { return false }
        return ExactSourceText.matches(first.rootIdentity, second.rootIdentity)
            && first.workspaceGeneration == second.workspaceGeneration
            && first.queryGeneration == second.queryGeneration
    }

    func workspaceSearchQueriesMatch(_ first: TextSearchQuery?, _ second: TextSearchQuery) -> Bool {
        guard let first else { return false }
        return ExactSourceText.matches(first.pattern, second.pattern)
            && first.caseSensitivity == second.caseSensitivity
            && first.wholeWord == second.wholeWord
    }

    static func workspaceSearchRootIdentity(for rootAuthority: WorkspaceFileSystemRootAuthority) -> String {
        rootAuthority.canonicalRootURL.path(percentEncoded: false)
    }

    func workspaceSearchAuthorityMatchesCurrentRoot(_ rootAuthority: WorkspaceFileSystemRootAuthority) -> Bool {
        workspaceRootURL.map { exactFileURLSpellingMatches($0, rootAuthority.originalRootURL) } == true
            && workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
            && workspaceRootContext.workspaceSearchRootAuthority == rootAuthority
    }
}

@MainActor
private final class WorkspaceSearchEventBatcher {
    private var pending: [WorkspaceSearchEvent] = []
    private var flushTask: Task<Void, Never>?
    private var hasDeliveredFirstResult = false
    private let onFlush: @MainActor ([WorkspaceSearchEvent]) -> Void

    init(onFlush: @escaping @MainActor ([WorkspaceSearchEvent]) -> Void) {
        self.onFlush = onFlush
    }

    func enqueue(_ event: WorkspaceSearchEvent) {
        pending.append(event)
        switch event {
        case .completed, .failed, .validationFailure:
            flushNow()
        case .fileResult:
            if !hasDeliveredFirstResult {
                hasDeliveredFirstResult = true
                flushNow()
            } else { scheduleFlushIfNeeded() }
        case .skippedFile, .progress:
            scheduleFlushIfNeeded()
        }
    }

    func flushNow() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        onFlush(batch)
    }

    func cancel() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll(keepingCapacity: false)
    }

    private func scheduleFlushIfNeeded() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 33_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            self?.flushNow()
        }
    }
}
