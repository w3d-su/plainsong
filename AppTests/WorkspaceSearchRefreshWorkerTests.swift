import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

@MainActor
final class WorkspaceSearchRefreshWorkerTests: XCTestCase {
    func testAccumulatorPublishesTerminalStateAndRestoresResultsOnFailure() {
        let previousContext = WorkspaceSearchContext(
            rootIdentity: "root",
            workspaceGeneration: 1,
            queryGeneration: 1
        )
        let replacementContext = WorkspaceSearchContext(
            rootIdentity: "root",
            workspaceGeneration: 1,
            queryGeneration: 2
        )
        let oldResult = activeSearchRefreshResult(
            path: "old.md",
            text: "old needle",
            needle: "needle"
        )
        let newResult = activeSearchRefreshResult(
            path: "new.md",
            text: "new needle",
            needle: "needle"
        )
        let previous = WorkspaceSearchState(
            activeQuery: TextSearchQuery(pattern: "needle"),
            queryGeneration: previousContext.queryGeneration,
            activeContext: previousContext,
            phase: .completed,
            fileResults: [oldResult]
        )
        let pending = WorkspaceSearchState(
            activeQuery: previous.activeQuery,
            queryGeneration: replacementContext.queryGeneration,
            activeContext: replacementContext,
            phase: .searching
        )
        var accumulator = WorkspaceSearchRefreshAccumulator(
            previousState: previous,
            state: pending
        )

        XCTAssertFalse(accumulator.apply(.fileResult(replacementContext, newResult)))
        XCTAssertEqual(accumulator.state.fileResults, [newResult])
        XCTAssertTrue(
            accumulator.apply(.failed(replacementContext, .unexpectedProducerFailure))
        )
        XCTAssertEqual(accumulator.state.fileResults, [oldResult])
        XCTAssertEqual(
            accumulator.state.phase,
            .serviceFailure(.unexpectedProducerFailure)
        )
    }

    func testWorkerIgnoresEventsFromAnotherSearchContext() async {
        let expectedContext = WorkspaceSearchContext(
            rootIdentity: "root",
            workspaceGeneration: 1,
            queryGeneration: 2
        )
        let staleContext = WorkspaceSearchContext(
            rootIdentity: "root",
            workspaceGeneration: 1,
            queryGeneration: 1
        )
        let state = WorkspaceSearchState(
            activeQuery: TextSearchQuery(pattern: "needle"),
            queryGeneration: expectedContext.queryGeneration,
            activeContext: expectedContext,
            phase: .searching
        )
        let staleResult = activeSearchRefreshResult(
            path: "stale.md",
            text: "stale needle",
            needle: "needle"
        )
        let currentResult = activeSearchRefreshResult(
            path: "current.md",
            text: "current needle",
            needle: "needle"
        )
        let stream = AsyncStream<WorkspaceSearchEvent> { continuation in
            continuation.yield(.fileResult(staleContext, staleResult))
            continuation.yield(.fileResult(expectedContext, currentResult))
            continuation.yield(.completed(expectedContext, activeSearchRefreshSummary()))
            continuation.finish()
        }

        let outcome = await collectWorkspaceSearchRefreshEvents(
            stream,
            previousState: state,
            state: state,
            expectedContext: expectedContext
        )
        guard case let .terminal(result) = outcome else {
            return XCTFail("expected a terminal worker result")
        }
        XCTAssertEqual(result.fileResults, [currentResult])
    }
}
