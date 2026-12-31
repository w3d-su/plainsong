import Foundation
import WorkspaceKit

enum WorkspaceSearchRefreshCollectionResult: Sendable {
    case terminal(WorkspaceSearchState)
    case endedWithoutTerminal
}

func collectWorkspaceSearchRefreshEvents(
    _ stream: AsyncStream<WorkspaceSearchEvent>,
    previousState: WorkspaceSearchState,
    state: WorkspaceSearchState
) async -> WorkspaceSearchRefreshCollectionResult {
    let worker = Task.detached(priority: .utility) {
        var accumulator = WorkspaceSearchRefreshAccumulator(
            previousState: previousState,
            state: state
        )
        for await event in stream {
            guard !Task.isCancelled else { return .endedWithoutTerminal }
            if accumulator.apply(event) {
                return .terminal(accumulator.state)
            }
        }
        return .endedWithoutTerminal
    }
    return await withTaskCancellationHandler {
        await worker.value
    } onCancel: {
        worker.cancel()
    }
}
