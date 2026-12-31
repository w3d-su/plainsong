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

    func restartActiveWorkspaceSearchWithFreshOverlays(preservingExistingResults: Bool = false) {
        guard let query = workspaceSearchState.activeQuery else { return }
        startWorkspaceSearch(
            query,
            cancellingPendingEditorNavigation: false,
            preservingExistingResults: preservingExistingResults
        )
    }

    /// Reload discards unsaved text that every window on the folder searched, and it writes
    /// nothing, so no folder event would refresh the other windows.
    func restartActiveWorkspaceSearchesAfterReload() {
        for facade in sharedWorkspaceFacades {
            facade.restartActiveWorkspaceSearchWithFreshOverlays()
        }
    }

    /// Every window on the folder searches the same unsaved text, so an edit here refreshes each
    /// one with a query after its own typing pause. Nothing is published per key.
    func restartActiveWorkspaceSearchAfterRelevantEdit(in session: DocumentSession) {
        let searchingFacades = sharedWorkspaceFacades.filter { $0.workspaceSearchState.activeQuery != nil }
        guard !searchingFacades.isEmpty,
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

        for facade in searchingFacades where facade.workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority) {
            facade.scheduleEditDrivenWorkspaceSearchRefresh()
        }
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
        cancellingPendingEditorNavigation: Bool,
        preservingExistingResults: Bool = false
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

        let context = beginWorkspaceSearch(
            query: query,
            rootAuthority: rootAuthority,
            preservingExistingResults: preservingExistingResults
        )
        installWorkspaceSearchTask(query: query, context: context)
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

            if let refresh = self?.workspaceSearchRefreshBuffer {
                let outcome = await collectWorkspaceSearchRefreshEvents(
                    provider.events(for: request),
                    previousState: refresh.previousState,
                    state: refresh.state,
                    expectedContext: context
                )
                if !Task.isCancelled,
                   case let .terminal(state) = outcome
                {
                    self?.commitWorkspaceSearchRefreshState(
                        state,
                        context: context,
                        taskToken: taskToken
                    )
                }
            } else {
                for await event in provider.events(for: request) {
                    guard !Task.isCancelled else { break }
                    self?.applyWorkspaceSearchEvent(
                        event,
                        expectedContext: context,
                        taskToken: taskToken
                    )
                }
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
        let state = workspaceSearchExecutionState()
        guard workspaceSearchTaskToken == taskToken,
              workspaceSearchQueriesMatch(state.activeQuery, query),
              workspaceSearchContextsMatch(state.activeContext, context),
              isActiveWorkspaceSearchExecutionContext(context),
              state.phase == .debouncing,
              workspaceSearchRootAuthority == rootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              let snapshot = workspaceSnapshot
        else {
            return nil
        }

        if workspaceSearchRefreshBuffer != nil {
            workspaceSearchRefreshBuffer!.beginSearch()
        } else {
            workspaceSearchState.phase = .searching
        }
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
        let state = workspaceSearchExecutionState()
        guard workspaceSearchTaskToken == taskToken,
              workspaceSearchContextsMatch(state.activeContext, context)
        else {
            return
        }
        if !wasCancelled, state.phase == .debouncing {
            failWorkspaceSearchExecution(with: .serviceFailure(.unexpectedProducerFailure))
            commitWorkspaceSearchRefreshBufferIfNeeded()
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
        let state = workspaceSearchExecutionState()
        guard workspaceSearchTaskToken == token,
              workspaceSearchContextsMatch(state.activeContext, context)
        else {
            return
        }

        workspaceSearchTask = nil
        workspaceSearchTaskToken = nil
        if wasCancelled {
            workspaceSearchRefreshBuffer = nil
            return
        }
        if state.phase == .searching || state.phase == .debouncing {
            failWorkspaceSearchExecution(with: .serviceFailure(.unexpectedProducerFailure))
        }
        commitWorkspaceSearchRefreshBufferIfNeeded()
    }

    /// Also drops a waiting edit-driven refresh: every caller ends the current search (a new
    /// query, a clear, a workspace-generation advance), so the refresh has nothing to refresh.
    func cancelWorkspaceSearchTask() {
        workspaceSearchEditRefresh.cancel()
        workspaceSearchTask?.cancel()
        workspaceSearchTask = nil
        workspaceSearchTaskToken = nil
        workspaceSearchRefreshBuffer = nil
    }

    func advanceWorkspaceSearchQueryGeneration() -> UInt64 {
        precondition(workspaceSearchQueryGeneration < .max, "Workspace search query generation exhausted")
        workspaceSearchQueryGeneration += 1
        return workspaceSearchQueryGeneration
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
