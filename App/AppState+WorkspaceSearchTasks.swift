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

        if let refreshIntent = workspaceSearchRefreshIntent,
           !isWorkspaceSearchReady
        {
            cancelWorkspaceSearchTask()
            cancelPendingWorkspaceSearchNavigationIfNeeded()
            workspaceSearchRefreshIntent = WorkspaceSearchRefreshIntent(
                query: query,
                rootURL: refreshIntent.rootURL,
                rootExpectation: refreshIntent.rootExpectation
            )
            workspaceSearchState = WorkspaceSearchState(
                queryGeneration: workspaceSearchQueryGeneration
            )
            return
        }

        workspaceSearchRefreshIntent = nil
        startWorkspaceSearch(query, cancellingPendingEditorNavigation: true)
    }

    func clearWorkspaceSearch() {
        workspaceSearchRefreshIntent = nil
        cancelWorkspaceSearchTask()
        cancelPendingWorkspaceSearchNavigationIfNeeded()
        workspaceSearchState = WorkspaceSearchState(
            queryGeneration: workspaceSearchQueryGeneration
        )
    }

    func teardownWorkspaceSearch() {
        clearWorkspaceSearch()
        resetWorkspaceSearchUIState()
    }

    func restartActiveWorkspaceSearchWithFreshOverlays() {
        guard let query = workspaceSearchState.activeQuery else { return }
        startWorkspaceSearch(query, cancellingPendingEditorNavigation: false)
    }

    func restartActiveWorkspaceSearchAfterRelevantEdit(in session: DocumentSession) {
        guard workspaceSearchState.activeQuery != nil,
              let rootAuthority = workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              registry.isShownByAnyWindow(session) || registry.isWarmSession(session)
        else {
            return
        }

        let sessionIdentity = ObjectIdentifier(session)
        let unanchoredWorkspaceLocation: WorkspaceFileSystemLocation? =
            if case let .proven(proof)? =
            unanchoredManagedSessionOwnershipProofs[sessionIdentity] {
                proof.installedWorkspaceLocation
            } else {
                nil
            }
        let retainedLocation = anchoredSessionFileBinding(for: session)?.location
            ?? unanchoredWorkspaceLocation
        guard retainedLocation?.rootAuthority == rootAuthority,
              let fileURL = retainedLocation?.fileURL,
              !detachedSessionURLs.contains(fileURL),
              let inferredKind = FileKind(url: fileURL),
              inferredKind == session.fileKind
        else {
            return
        }

        scheduleEditDrivenWorkspaceSearchRefresh()
    }

    func invalidateWorkspaceSearchForWorkspaceGenerationAdvance() {
        cancelWorkspaceSearchTask()
        cancelPendingWorkspaceSearchNavigationIfNeeded()
        workspaceSearchState = WorkspaceSearchState(
            queryGeneration: workspaceSearchQueryGeneration
        )
    }
}

@MainActor
extension AppState {
    func startWorkspaceSearch(
        _ query: TextSearchQuery,
        cancellingPendingEditorNavigation: Bool
    ) {
        cancelWorkspaceSearchTask()
        if cancellingPendingEditorNavigation {
            cancelPendingWorkspaceSearchNavigationIfNeeded()
        }

        guard workspaceSnapshot != nil,
              let rootAuthority = workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority)
        else {
            workspaceSearchState = WorkspaceSearchState(
                queryGeneration: workspaceSearchQueryGeneration
            )
            return
        }

        let context = beginWorkspaceSearch(query: query, rootAuthority: rootAuthority)
        installWorkspaceSearchTask(query: query, context: context)
    }

    func beginWorkspaceSearch(
        query: TextSearchQuery,
        rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> WorkspaceSearchContext {
        let queryGeneration = advanceWorkspaceSearchQueryGeneration()
        let context = WorkspaceSearchContext(
            rootIdentity: Self.workspaceSearchRootIdentity(for: rootAuthority),
            workspaceGeneration: workspaceGeneration,
            queryGeneration: queryGeneration
        )
        workspaceSearchState = WorkspaceSearchState(
            activeQuery: query,
            queryGeneration: queryGeneration,
            activeContext: context,
            phase: .debouncing
        )
        return context
    }

    func installWorkspaceSearchTask(
        query: TextSearchQuery,
        context: WorkspaceSearchContext
    ) {
        let taskToken = UUID()
        workspaceSearchTaskToken = taskToken
        let debounceNanoseconds = workspaceSearchDebounceNanoseconds
        let provider = workspaceSearchStreamProvider

        workspaceSearchTask = Task { @MainActor [weak self] in
            guard await Self.waitForWorkspaceSearchDebounce(debounceNanoseconds) else {
                self?.finishWorkspaceSearchTask(
                    token: taskToken,
                    context: context,
                    wasCancelled: true
                )
                return
            }

            guard !Task.isCancelled,
                  let rootAuthority = self?.workspaceSearchRootAuthority,
                  self?.workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority) == true
            else {
                self?.finishWorkspaceSearchTask(
                    token: taskToken,
                    context: context,
                    wasCancelled: Task.isCancelled
                )
                return
            }

            let dirtyOverlays: WorkspaceSearchOverlayCollection
            do {
                guard let overlays = try await self?.workspaceSearchDirtyOverlays(
                    rootAuthority: rootAuthority
                ) else {
                    throw CancellationError()
                }
                dirtyOverlays = overlays
            } catch {
                self?.failWorkspaceSearchPreparation(
                    context: context,
                    taskToken: taskToken,
                    wasCancelled: Task.isCancelled || error is CancellationError
                )
                return
            }

            guard !Task.isCancelled,
                  let request = self?.prepareWorkspaceSearchRequest(
                      query: query,
                      context: context,
                      taskToken: taskToken,
                      rootAuthority: rootAuthority,
                      dirtyOverlays: dirtyOverlays
                  )
            else {
                self?.finishWorkspaceSearchTask(
                    token: taskToken,
                    context: context,
                    wasCancelled: Task.isCancelled
                )
                return
            }

            let batcher = WorkspaceSearchEventBatcher { [weak self] batch in
                self?.applyWorkspaceSearchEvents(
                    batch,
                    expectedContext: context,
                    taskToken: taskToken
                )
            }
            defer { batcher.cancel() }

            for await event in provider.events(for: request) {
                guard !Task.isCancelled else { break }
                batcher.enqueue(event)
            }
            if !Task.isCancelled {
                batcher.flushNow()
            }

            self?.finishWorkspaceSearchTask(
                token: taskToken,
                context: context,
                wasCancelled: Task.isCancelled
            )
        }
    }

    static func waitForWorkspaceSearchDebounce(_ nanoseconds: UInt64) async -> Bool {
        guard nanoseconds > 0 else { return !Task.isCancelled }
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    func prepareWorkspaceSearchRequest(
        query: TextSearchQuery,
        context: WorkspaceSearchContext,
        taskToken: UUID,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        dirtyOverlays: WorkspaceSearchOverlayCollection
    ) -> WorkspaceSearchRequest? {
        guard workspaceSearchTaskToken == taskToken,
              workspaceSearchQueriesMatch(workspaceSearchState.activeQuery, query),
              workspaceSearchContextsMatch(workspaceSearchState.activeContext, context),
              isActiveWorkspaceSearchContext(context),
              workspaceSearchState.phase == .debouncing,
              workspaceSearchRootAuthority == rootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              let snapshot = workspaceSnapshot
        else {
            return nil
        }

        workspaceSearchState.phase = .searching
        return WorkspaceSearchRequest(
            rootAuthority: rootAuthority,
            rootIdentity: context.rootIdentity,
            snapshot: snapshot,
            workspaceGeneration: context.workspaceGeneration,
            queryGeneration: context.queryGeneration,
            query: query,
            dirtyOverlays: dirtyOverlays,
            limits: workspaceSearchLimits
        )
    }

    func failWorkspaceSearchPreparation(
        context: WorkspaceSearchContext,
        taskToken: UUID,
        wasCancelled: Bool
    ) {
        guard workspaceSearchTaskToken == taskToken,
              workspaceSearchContextsMatch(workspaceSearchState.activeContext, context)
        else {
            return
        }
        if !wasCancelled, workspaceSearchState.phase == .debouncing {
            workspaceSearchState.phase = .serviceFailure(.unexpectedProducerFailure)
        }
        finishWorkspaceSearchTask(
            token: taskToken,
            context: context,
            wasCancelled: wasCancelled
        )
    }

    func finishWorkspaceSearchTask(
        token: UUID,
        context: WorkspaceSearchContext,
        wasCancelled: Bool
    ) {
        guard workspaceSearchTaskToken == token,
              workspaceSearchContextsMatch(workspaceSearchState.activeContext, context)
        else {
            return
        }

        workspaceSearchTask = nil
        workspaceSearchTaskToken = nil
        if !wasCancelled,
           workspaceSearchState.phase == .searching || workspaceSearchState.phase == .debouncing
        {
            workspaceSearchState.phase = .serviceFailure(.unexpectedProducerFailure)
        }
    }

    /// Also drops a waiting edit-driven refresh: every caller ends the current search (a new
    /// query, a clear, a workspace-generation advance), so the refresh has nothing to refresh.
    func cancelWorkspaceSearchTask() {
        workspaceSearchEditRefresh.cancel()
        workspaceSearchTask?.cancel()
        workspaceSearchTask = nil
        workspaceSearchTaskToken = nil
    }

    func advanceWorkspaceSearchQueryGeneration() -> UInt64 {
        precondition(workspaceSearchQueryGeneration < .max, "Workspace search query generation exhausted")
        workspaceSearchQueryGeneration += 1
        return workspaceSearchQueryGeneration
    }

    func isActiveWorkspaceSearchContext(_ context: WorkspaceSearchContext) -> Bool {
        guard let rootAuthority = workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              workspaceSearchContextsMatch(workspaceSearchState.activeContext, context),
              workspaceSearchState.queryGeneration == context.queryGeneration,
              workspaceGeneration == context.workspaceGeneration,
              ExactSourceText.matches(
                  Self.workspaceSearchRootIdentity(for: rootAuthority),
                  context.rootIdentity
              )
        else {
            return false
        }

        return true
    }

    func workspaceSearchContextsMatch(
        _ first: WorkspaceSearchContext?,
        _ second: WorkspaceSearchContext
    ) -> Bool {
        guard let first else { return false }
        return ExactSourceText.matches(first.rootIdentity, second.rootIdentity)
            && first.workspaceGeneration == second.workspaceGeneration
            && first.queryGeneration == second.queryGeneration
    }

    func workspaceSearchQueriesMatch(
        _ first: TextSearchQuery?,
        _ second: TextSearchQuery
    ) -> Bool {
        guard let first else { return false }
        return ExactSourceText.matches(first.pattern, second.pattern)
            && first.caseSensitivity == second.caseSensitivity
            && first.wholeWord == second.wholeWord
    }

    static func workspaceSearchRootIdentity(
        for rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> String {
        rootAuthority.canonicalRootURL.path(percentEncoded: false)
    }

    func workspaceSearchAuthorityMatchesCurrentRoot(
        _ rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> Bool {
        workspaceRootURL.map {
            exactFileURLSpellingMatches($0, rootAuthority.originalRootURL)
        } == true
            && workspaceInstalledCaptureGeneration == workspaceGeneration
            && workspaceSearchRootAuthority == rootAuthority
    }
}

/// Coalesces streaming search events onto ~30 Hz UI publishes while flushing the first
/// match and terminal events immediately so streaming bursts never flood `AppState`.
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
            } else {
                scheduleFlushIfNeeded()
            }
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
            do {
                try await Task.sleep(nanoseconds: 33_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flushNow()
        }
    }
}
