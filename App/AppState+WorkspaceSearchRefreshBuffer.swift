import Foundation
import MarkdownCore
import WorkspaceKit

/// Holds an edit-driven search off the published state until its terminal event.
///
/// The previous results remain visible while the replacement search reads the folder. Events
/// mutate this buffer on the main actor, so a file result or progress event cannot publish the
/// search store. A completed or failed run commits exactly once. Cancellation drops the buffer.
struct WorkspaceSearchRefreshBuffer {
    let previousState: WorkspaceSearchState
    var state: WorkspaceSearchState

    init(previousState: WorkspaceSearchState, query: TextSearchQuery, context: WorkspaceSearchContext) {
        self.previousState = previousState
        var state = previousState
        state.activeQuery = query
        state.queryGeneration = context.queryGeneration
        state.activeContext = context
        state.phase = .debouncing
        self.state = state
    }

    mutating func beginSearch() {
        state.fileResults.removeAll(keepingCapacity: true)
        state.skippedFiles.removeAll(keepingCapacity: true)
        state.progress = nil
        state.summary = nil
        state.phase = .searching
    }

    mutating func retainPreviousResultsForFailure() {
        state.fileResults = previousState.fileResults
        state.skippedFiles = previousState.skippedFiles
        state.progress = previousState.progress
        state.summary = previousState.summary
    }
}

@MainActor
extension AppState {
    func beginWorkspaceSearch(
        query: TextSearchQuery,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        preservingExistingResults: Bool = false
    ) -> WorkspaceSearchContext {
        let queryGeneration = advanceWorkspaceSearchQueryGeneration()
        let context = WorkspaceSearchContext(
            rootIdentity: Self.workspaceSearchRootIdentity(for: rootAuthority),
            workspaceGeneration: workspaceGeneration,
            queryGeneration: queryGeneration
        )
        if preservingExistingResults {
            workspaceSearchRefreshBuffer = WorkspaceSearchRefreshBuffer(
                previousState: workspaceSearchState,
                query: query,
                context: context
            )
        } else {
            workspaceSearchState = WorkspaceSearchState(
                activeQuery: query,
                queryGeneration: queryGeneration,
                activeContext: context,
                phase: .debouncing
            )
        }
        return context
    }

    func workspaceSearchExecutionState() -> WorkspaceSearchState {
        workspaceSearchRefreshBuffer?.state ?? workspaceSearchState
    }

    func withWorkspaceSearchExecutionState<Result>(
        _ body: (inout WorkspaceSearchState) -> Result
    ) -> Result {
        if workspaceSearchRefreshBuffer != nil {
            return body(&workspaceSearchRefreshBuffer!.state)
        }
        return body(&workspaceSearchState)
    }

    func commitWorkspaceSearchRefreshBufferIfNeeded() {
        guard let buffer = workspaceSearchRefreshBuffer else { return }
        workspaceSearchRefreshBuffer = nil
        workspaceSearchState = buffer.state
    }

    func failWorkspaceSearchExecution(with phase: WorkspaceSearchState.Phase) {
        if workspaceSearchRefreshBuffer != nil {
            workspaceSearchRefreshBuffer!.retainPreviousResultsForFailure()
            workspaceSearchRefreshBuffer!.state.phase = phase
        } else {
            workspaceSearchState.phase = phase
        }
    }

    func isActiveWorkspaceSearchContext(_ context: WorkspaceSearchContext) -> Bool {
        isActiveWorkspaceSearchContext(context, in: workspaceSearchState)
    }

    func isActiveWorkspaceSearchExecutionContext(_ context: WorkspaceSearchContext) -> Bool {
        isActiveWorkspaceSearchContext(context, in: workspaceSearchExecutionState())
    }

    private func isActiveWorkspaceSearchContext(
        _ context: WorkspaceSearchContext,
        in state: WorkspaceSearchState
    ) -> Bool {
        guard let rootAuthority = workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              workspaceSearchContextsMatch(state.activeContext, context),
              state.queryGeneration == context.queryGeneration,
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
}
