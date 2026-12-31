import Combine
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

@MainActor
final class WorkspaceSearchEditRefreshBatchTests: XCTestCase {
    func testRefreshAccumulatorPublishesTerminalStateAndRestoresResultsOnFailure() {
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

    func testRefreshWorkerIgnoresEventsFromAnotherSearchContext() async {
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

    func testEditRefreshKeepsOldResultsUntilCompletedReplacement() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "old needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        let oldResult = try await completeEditRefreshBaseline(
            appState: appState,
            provider: provider,
            text: "old needle"
        )
        appState.workspaceSearchEditRefresh.delayNanoseconds = 20_000_000

        appState.applyAuthorizedEditorText("new needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("replacement search") { provider.requests.count == 2 }
        let replacement = provider.requests[1]
        let replacementContext = activeSearchRefreshContext(replacement)
        let newResult = activeSearchRefreshResult(
            path: "a.md",
            text: "new needle",
            needle: "needle"
        )

        XCTAssertEqual(appState.workspaceSearchState.fileResults, [oldResult])
        provider.yield(.fileResult(replacementContext, newResult), to: 1)
        provider.yield(
            .progress(
                replacementContext,
                WorkspaceSearchProgress(completedFileCount: 1, candidateFileCount: 1)
            ),
            to: 1
        )
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(
            appState.workspaceSearchState.fileResults,
            [oldResult],
            "edit-driven refresh keeps the previous result visible until completion"
        )

        provider.yield(
            .completed(replacementContext, activeSearchRefreshSummary()),
            to: 1
        )
        provider.finish(1)
        try await waitForActiveSearchRefresh("replacement result commit") {
            appState.workspaceSearchState.fileResults == [newResult]
        }
        XCTAssertEqual(appState.workspaceSearchState.phase, .completed)
    }

    func testEditRefreshIgnoresStaleEventsAfterCancellationAndReplacement() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "old needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        let oldResult = try await completeEditRefreshBaseline(
            appState: appState,
            provider: provider,
            text: "old needle"
        )
        appState.workspaceSearchEditRefresh.delayNanoseconds = 20_000_000

        appState.applyAuthorizedEditorText("first needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("first replacement search") { provider.requests.count == 2 }
        let staleRequest = provider.requests[1]
        let staleToken = try XCTUnwrap(appState.workspaceSearchTaskToken)

        appState.applyAuthorizedEditorText("second needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("second replacement search") { provider.requests.count == 3 }
        let currentToken = try XCTUnwrap(appState.workspaceSearchTaskToken)
        let currentRequest = provider.requests[2]
        let staleEvent = WorkspaceSearchEvent.fileResult(
            activeSearchRefreshContext(staleRequest),
            activeSearchRefreshResult(path: "a.md", text: "stale needle", needle: "needle")
        )
        appState.applyWorkspaceSearchEvent(
            staleEvent,
            expectedContext: activeSearchRefreshContext(staleRequest),
            taskToken: staleToken
        )
        XCTAssertEqual(appState.workspaceSearchState.fileResults, [oldResult])

        appState.cancelWorkspaceSearchTask()
        let currentEvent = WorkspaceSearchEvent.fileResult(
            activeSearchRefreshContext(currentRequest),
            activeSearchRefreshResult(path: "a.md", text: "cancelled needle", needle: "needle")
        )
        appState.applyWorkspaceSearchEvent(
            currentEvent,
            expectedContext: activeSearchRefreshContext(currentRequest),
            taskToken: currentToken
        )
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(appState.workspaceSearchState.fileResults, [oldResult])
        XCTAssertEqual(appState.workspaceSearchState.phase, .completed)
        XCTAssertNil(appState.workspaceSearchRefreshBuffer)
    }

    func testEditRefreshFailurePublishesFailureAndRetainsOldResults() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "old needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        let oldResult = try await completeEditRefreshBaseline(
            appState: appState,
            provider: provider,
            text: "old needle"
        )
        appState.workspaceSearchEditRefresh.delayNanoseconds = 20_000_000
        var publishCount = 0
        let probe = appState.windowState.workspaceSearchStore.objectWillChange.sink {
            publishCount += 1
        }
        defer { probe.cancel() }

        appState.applyAuthorizedEditorText("failed needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("failure search") { provider.requests.count == 2 }
        let request = provider.requests[1]
        provider.yield(
            .failed(activeSearchRefreshContext(request), .unexpectedProducerFailure),
            to: 1
        )
        provider.finish(1)
        try await waitForActiveSearchRefresh("failure commit") {
            if case .serviceFailure(.unexpectedProducerFailure) = appState.workspaceSearchState.phase {
                return true
            }
            return false
        }
        XCTAssertEqual(appState.workspaceSearchState.fileResults, [oldResult])
        XCTAssertEqual(publishCount, 1, "failure commits one final search state")
    }

    func testEditRefreshDoesNotPublishForIndividualEvents() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "old needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        _ = try await completeEditRefreshBaseline(
            appState: appState,
            provider: provider,
            text: "old needle"
        )
        appState.workspaceSearchEditRefresh.delayNanoseconds = 20_000_000
        var publishCount = 0
        let probe = appState.windowState.workspaceSearchStore.objectWillChange.sink {
            publishCount += 1
        }
        defer { probe.cancel() }

        appState.applyAuthorizedEditorText("new needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("batched search") { provider.requests.count == 2 }
        let request = provider.requests[1]
        let context = activeSearchRefreshContext(request)
        provider.yield(
            .fileResult(
                context,
                activeSearchRefreshResult(path: "a.md", text: "new needle", needle: "needle")
            ),
            to: 1
        )
        provider.yield(
            .skippedFile(
                context,
                WorkspaceSearchSkippedFile(relativePath: "missing.md", reason: .disappeared)
            ),
            to: 1
        )
        provider.yield(
            .progress(context, WorkspaceSearchProgress(completedFileCount: 1, candidateFileCount: 1)),
            to: 1
        )
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(publishCount, 0, "file, skipped and progress events stay in the buffer")

        provider.yield(.completed(context, activeSearchRefreshSummary()), to: 1)
        provider.finish(1)
        try await waitForActiveSearchRefresh("batched state publication") {
            appState.workspaceSearchRefreshBuffer == nil
                && appState.workspaceSearchState.fileResults.count == 1
                && appState.workspaceSearchState.fileResults[0].contentFingerprint
                == WorkspaceSearchContentFingerprint(text: "new needle")
        }
        XCTAssertEqual(publishCount, 1, "the terminal event publishes once")
    }

    func testEditRefreshKeepsOldResultActivationContextWhileReplacementRuns() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "old needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("baseline search") { provider.requests.count == 1 }
        let baselineRequest = provider.requests[0]
        let baselineContext = activeSearchRefreshContext(baselineRequest)
        let range = ("old needle" as NSString).range(of: "needle")
        let rootAuthority = try XCTUnwrap(appState.workspaceSearchRootAuthority)
        let location = try rootAuthority.canonicalizedLocation(
            forFileURL: fixture.rootURL.appendingPathComponent("a.md")
        )
        guard case let .regular(identity) = WorkspaceNoFollowFileInspector.status(at: location) else {
            return XCTFail("expected the fixture file to be regular")
        }
        let oldResult = WorkspaceSearchFileResult(
            relativePath: "a.md",
            contentFingerprint: WorkspaceSearchContentFingerprint(text: "old needle"),
            matches: [TextSearchMatch(
                range: range,
                line: 1,
                preview: "old needle",
                previewMatchRange: range
            )],
            isTruncated: false,
            fileAuthority: WorkspaceSearchFileAuthority(location: location, identity: identity)
        )
        provider.yield(.fileResult(baselineContext, oldResult), to: 0)
        provider.yield(.completed(baselineContext, activeSearchRefreshSummary()), to: 0)
        provider.finish(0)
        try await waitForActiveSearchRefresh("baseline completion") {
            appState.workspaceSearchState.phase == .completed
        }

        appState.workspaceSearchEditRefresh.delayNanoseconds = 20_000_000
        appState.applyAuthorizedEditorText("new needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("replacement search") { provider.requests.count == 2 }
        let replacementContext = activeSearchRefreshContext(provider.requests[1])

        XCTAssertTrue(
            appState.isActiveWorkspaceSearchContext(baselineContext),
            "the last published result remains a valid activation context"
        )
        XCTAssertTrue(appState.isActiveWorkspaceSearchExecutionContext(replacementContext))
        let rowID = WorkspaceSearchResultRowID(
            relativePath: "a.md",
            queryGeneration: baselineContext.queryGeneration,
            match: oldResult.matches[0],
            ordinal: 0
        )
        XCTAssertNotNil(
            WorkspaceSearchResultsPresenter.activationLookup(
                rowID: rowID,
                searchState: appState.workspaceSearchState
            )
        )
    }

    private func completeEditRefreshBaseline(
        appState: AppState,
        provider: ActiveSearchRefreshProvider,
        text: String
    ) async throws -> WorkspaceSearchFileResult {
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("baseline search") { provider.requests.count == 1 }
        let request = provider.requests[0]
        let context = activeSearchRefreshContext(request)
        let result = activeSearchRefreshResult(path: "a.md", text: text, needle: "needle")
        provider.yield(.fileResult(context, result), to: 0)
        provider.yield(.completed(context, activeSearchRefreshSummary()), to: 0)
        provider.finish(0)
        try await waitForActiveSearchRefresh("baseline completion") {
            appState.workspaceSearchState.phase == .completed
        }
        return result
    }
}

private func activeSearchRefreshSummary() -> WorkspaceSearchSummary {
    WorkspaceSearchSummary(
        candidateFileCount: 1,
        searchedFileCount: 1,
        skippedFileCount: 0,
        ignoredFileCount: 0,
        totalEmittedMatchCount: 1,
        truncatedFilePaths: [],
        isGloballyTruncated: false,
        skippedFiles: [],
        omittedSkippedFileCount: 0,
        readInstrumentation: .init(
            diskReadCount: 1,
            diskReadByteCount: 11,
            maximumConcurrentReads: 1,
            maximumBufferedReadCount: 0,
            maximumOutstandingReadCount: 1
        )
    )
}
