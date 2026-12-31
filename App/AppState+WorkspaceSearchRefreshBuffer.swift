import Foundation
import MarkdownCore
import WorkspaceKit

/// Holds an edit-driven search off the published state until its terminal event.
///
/// The previous results remain visible while the replacement search reads the folder. Events
/// are accumulated by the edit-refresh worker, so a file result or progress event cannot publish
/// the search store or sort results on the main actor. A completed or failed run commits exactly
/// once. Cancellation drops the buffer.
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

/// Accumulates one edit-driven replacement without touching AppState or its published store.
/// `WorkspaceSearchEvent` and `WorkspaceSearchState` are value types, so the worker can own this
/// state safely until the terminal result returns to the main actor.
struct WorkspaceSearchRefreshAccumulator: Sendable {
    private let previousState: WorkspaceSearchState
    private(set) var state: WorkspaceSearchState

    init(previousState: WorkspaceSearchState, state: WorkspaceSearchState) {
        self.previousState = previousState
        self.state = state
    }

    /// Returns true when the event is terminal and the accumulated state is ready to publish.
    mutating func apply(_ event: WorkspaceSearchEvent) -> Bool {
        switch event {
        case let .fileResult(_, result):
            applyFileResult(result)
            return false
        case let .skippedFile(_, skippedFile):
            applySkippedFile(skippedFile)
            return false
        case let .progress(_, progress):
            state.progress = progress
            return false
        case let .completed(_, summary):
            state.summary = summary
            state.skippedFiles = summary.skippedFiles.sorted {
                Self.pathLessThan($0.relativePath, $1.relativePath)
            }
            state.phase = .completed
            return true
        case let .failed(_, failure):
            retainPreviousResults()
            state.phase = .serviceFailure(failure)
            return true
        case let .validationFailure(_, validationError):
            retainPreviousResults()
            state.phase = .validationFailure(validationError)
            return true
        }
    }

    private mutating func applyFileResult(_ result: WorkspaceSearchFileResult) {
        let results = state.fileResults
        var lower = 0
        var upper = results.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if Self.pathLessThan(results[middle].relativePath, result.relativePath) {
                lower = middle + 1
            } else {
                upper = middle
            }
        }

        var index = lower
        while index < results.count,
              !Self.pathLessThan(result.relativePath, results[index].relativePath)
        {
            if ExactSourceText.matches(results[index].relativePath, result.relativePath) {
                state.fileResults[index] = result
                return
            }
            index += 1
        }
        state.fileResults.insert(result, at: lower)
    }

    private mutating func applySkippedFile(_ skippedFile: WorkspaceSearchSkippedFile) {
        if let existingIndex = state.skippedFiles.firstIndex(where: {
            ExactSourceText.matches($0.relativePath, skippedFile.relativePath)
        }) {
            state.skippedFiles[existingIndex] = skippedFile
        } else {
            state.skippedFiles.append(skippedFile)
        }
        state.skippedFiles.sort {
            Self.pathLessThan($0.relativePath, $1.relativePath)
        }
    }

    private mutating func retainPreviousResults() {
        state.fileResults = previousState.fileResults
        state.skippedFiles = previousState.skippedFiles
        state.progress = previousState.progress
        state.summary = previousState.summary
    }

    private static func pathLessThan(_ first: String, _ second: String) -> Bool {
        first.utf8.lexicographicallyPrecedes(second.utf8)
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

    func commitWorkspaceSearchRefreshState(
        _ state: WorkspaceSearchState,
        context: WorkspaceSearchContext,
        taskToken: UUID
    ) {
        guard workspaceSearchRefreshBuffer != nil,
              workspaceSearchTaskToken == taskToken,
              workspaceSearchContextsMatch(state.activeContext, context),
              isActiveWorkspaceSearchExecutionContext(context)
        else {
            return
        }
        workspaceSearchRefreshBuffer = nil
        workspaceSearchState = state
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
