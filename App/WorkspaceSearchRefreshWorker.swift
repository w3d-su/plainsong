import Foundation
import WorkspaceKit

enum WorkspaceSearchRefreshCollectionResult: Sendable {
    case terminal(WorkspaceSearchState)
    case endedWithoutTerminal
}

func collectWorkspaceSearchRefreshEvents(
    _ stream: AsyncStream<WorkspaceSearchEvent>,
    previousState: WorkspaceSearchState,
    state: WorkspaceSearchState,
    expectedContext: WorkspaceSearchContext
) async -> WorkspaceSearchRefreshCollectionResult {
    // CI's Swift 6.1 does not infer this multi-statement closure's result type.
    let worker = Task.detached(priority: .utility) { () -> WorkspaceSearchRefreshCollectionResult in
        var accumulator = WorkspaceSearchRefreshAccumulator(
            previousState: previousState,
            state: state
        )
        for await event in stream {
            guard !Task.isCancelled else { return .endedWithoutTerminal }
            guard event.workspaceSearchContext == expectedContext else { continue }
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

private extension WorkspaceSearchEvent {
    var workspaceSearchContext: WorkspaceSearchContext {
        switch self {
        case let .fileResult(context, _),
             let .skippedFile(context, _),
             let .progress(context, _),
             let .completed(context, _),
             let .failed(context, _),
             let .validationFailure(context, _):
            context
        }
    }
}
