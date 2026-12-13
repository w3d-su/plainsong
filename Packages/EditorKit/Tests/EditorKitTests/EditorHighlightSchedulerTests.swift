@testable import EditorKit
import XCTest

@MainActor
final class EditorHighlightSchedulerTests: XCTestCase {
    func testBindingObservationConsumesOnlyOnePendingLocalEdit() async throws {
        let debounce = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { await debounce.wait() })
        let recorder = ApplyRecorder()
        let binding = EditorDocumentBindingID()
        let source = String(repeating: "An ordinary paragraph.\n", count: 500)
        scheduler.restart(revision: 1, localEdit: source, bindingID: binding) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 1 }
        XCTAssertTrue(scheduler.consumeLocalEdit(source, bindingID: binding))
        XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: binding))
        debounce.releaseAll()
        try await waitUntil { recorder.applied == [1] }
    }

    func testChangedSourceOrBindingCannotConsumeLocalEdit() {
        let scheduler = EditorHighlightScheduler()
        defer { scheduler.cancel() }
        let binding = EditorDocumentBindingID()
        let prefix = String(repeating: "paragraph\n", count: 500)
        let source = prefix + "é"
        scheduler.restart(revision: 1, localEdit: source, bindingID: binding) { _ in }
        XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: EditorDocumentBindingID()))
        scheduler.restart(revision: 2, localEdit: source, bindingID: binding) { _ in }
        XCTAssertFalse(scheduler.consumeLocalEdit(prefix + "e\u{301}", bindingID: binding))
        scheduler.restart(revision: 3, localEdit: source, bindingID: binding) { _ in }
        XCTAssertFalse(scheduler.consumeLocalEdit(prefix + "è", bindingID: binding))
        scheduler.restart(revision: 4, localEdit: source) { _ in }
        XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: nil))
    }

    func testInactiveRestartCannotSuppressAnObservation() {
        let scheduler = EditorHighlightScheduler()
        let source = String(repeating: "paragraph\n", count: 500)
        let binding = EditorDocumentBindingID()
        scheduler.cancel()
        scheduler.restart(revision: 1, localEdit: source, bindingID: binding) { _ in
            XCTFail("Inactive scheduler applied a request")
        }
        XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: binding))
        scheduler.activate()
        scheduler.restart(revision: 2, localEdit: source, bindingID: binding) { _ in }
        XCTAssertTrue(scheduler.consumeLocalEdit(source, bindingID: binding))
        scheduler.cancel()
    }

    func testStartedSupersededOrCancelledHighlightsCannotSuppressNewObservations() async throws {
        let scheduler = EditorHighlightScheduler(debounce: { true })
        let recorder = ApplyRecorder()
        let binding = EditorDocumentBindingID()
        let source = String(repeating: "paragraph\n", count: 500)
        scheduler.restart(revision: 1, localEdit: source, bindingID: binding) { revision in
            XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: binding))
            recorder.applied.append(revision)
        }
        try await waitUntil { recorder.applied == [1] }
        scheduler.restart(revision: 2, localEdit: source, bindingID: binding) { _ in }
        scheduler.restart(revision: 3) { _ in }
        XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: binding))
        scheduler.restart(revision: 4, localEdit: source, bindingID: binding) { _ in }
        scheduler.cancel()
        XCTAssertFalse(scheduler.consumeLocalEdit(source, bindingID: binding))
    }

    func testRapidRestartsKeepOneInFlightAndApplyExactlyTheFinalRevision() async throws {
        let debounce = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { await debounce.wait() })
        let recorder = ApplyRecorder()
        scheduler.restart(revision: 1) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 1 }
        for revision in 2 ... 50 {
            scheduler.restart(revision: revision) { recorder.applied.append($0) }
        }
        // Debounces can overlap a cancelled wait; only parses are serialized.
        try await waitUntil { debounce.arrivals == 50 }
        debounce.releaseAll()
        try await waitUntil { debounce.results.count == 50 && recorder.applied == [50] }
        XCTAssertEqual(debounce.results.filter { !$0 }.count, 49)
        XCTAssertEqual(debounce.results.filter { $0 }.count, 1)
    }

    func testEveryStartedSupersededRequestIsCancelled() async throws {
        let debounce = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { await debounce.wait() })
        let recorder = ApplyRecorder()
        scheduler.restart(revision: 1) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 1 }
        for revision in 2 ... 50 {
            scheduler.restart(revision: revision) { recorder.applied.append($0) }
            debounce.releaseAll()
            try await waitUntil { debounce.arrivals == revision }
        }
        debounce.releaseAll()
        try await waitUntil { debounce.results.count == 50 && recorder.applied == [50] }
        XCTAssertEqual(recorder.applied, [50])
        XCTAssertEqual(debounce.results.filter { !$0 }.count, 49)
        XCTAssertEqual(debounce.results.filter { $0 }.count, 1)
    }

    func testSupersessionDuringParseWaitsForCancelledParseBeforeStartingFinalRequest() async throws {
        let parse = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { true })
        let recorder = ApplyRecorder()
        let apply: @MainActor (Int) async -> Void = { revision in
            _ = await parse.wait()
            recorder.finishedCancelled[revision] = Task.isCancelled
            if !Task.isCancelled { recorder.applied.append(revision) }
        }
        scheduler.restart(revision: 1, apply: apply)
        try await waitUntil { parse.arrivals == 1 }
        for revision in 2 ... 50 {
            scheduler.restart(revision: revision, apply: apply)
        }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertEqual(parse.arrivals, 1)
        parse.releaseAll()
        try await waitUntil { parse.arrivals == 2 }
        parse.releaseAll()
        try await waitUntil { recorder.finishedCancelled.count == 2 }
        XCTAssertEqual(recorder.finishedCancelled, [1: true, 50: false])
        XCTAssertEqual(recorder.applied, [50])
        XCTAssertEqual(parse.maximumInFlight, 1)
    }

    func testCancelDropsBothExecutingAndPendingRequestsAndAllowsRestart() async throws {
        let debounce = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { await debounce.wait() })
        let recorder = ApplyRecorder()
        scheduler.restart(revision: 1) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 1 }
        scheduler.restart(revision: 2) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 2 }
        scheduler.cancel()
        debounce.releaseAll()
        try await waitUntil { debounce.results.count == 2 }
        for _ in 0 ..< 50 {
            await Task.yield()
        }
        XCTAssertEqual(debounce.arrivals, 2)
        XCTAssertEqual(recorder.applied, [])
        scheduler.activate()
        scheduler.restart(revision: 3) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 3 }
        debounce.releaseAll()
        try await waitUntil { recorder.applied == [3] }
    }

    func testFinalDebounceCompletesWhileCancelledParseIsStillReturning() async throws {
        let debounce = ManualGate()
        let parse = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { await debounce.wait() })
        let recorder = ApplyRecorder()
        let apply: @MainActor (Int) async -> Void = { revision in
            _ = await parse.wait()
            if !Task.isCancelled { recorder.applied.append(revision) }
        }
        scheduler.restart(revision: 1, apply: apply)
        try await waitUntil { debounce.arrivals == 1 }
        debounce.releaseAll()
        try await waitUntil { parse.arrivals == 1 }
        scheduler.restart(revision: 2, apply: apply)
        try await waitUntil { debounce.arrivals == 2 }
        debounce.releaseAll()
        try await waitUntil { debounce.results.count == 2 }
        XCTAssertEqual(parse.arrivals, 1, "final debounce finishes without overlapping parses")
        parse.releaseAll()
        try await waitUntil { parse.arrivals == 2 }
        XCTAssertEqual(debounce.arrivals, 2, "no second debounce after the old parse returns")
        parse.releaseAll()
        try await waitUntil { recorder.applied == [2] }
        XCTAssertEqual(parse.maximumInFlight, 1)
    }

    func testQueuedViewportRestartAfterDisappearIsIgnoredUntilAppearance() async throws {
        let debounce = ManualGate()
        let scheduler = EditorHighlightScheduler(debounce: { await debounce.wait() })
        let recorder = ApplyRecorder()
        // Gate the viewport callback so its delivery after cancel is deterministic.
        let delivery = ManualGate()
        let viewport = Task { @MainActor in
            _ = await delivery.wait()
            scheduler.restart(revision: 1) { recorder.applied.append($0) }
        }
        try await waitUntil { delivery.arrivals == 1 }
        scheduler.cancel()
        delivery.releaseAll()
        await viewport.value
        XCTAssertEqual(debounce.arrivals, 0, "inactive restart must not even start a debounce")
        XCTAssertEqual(recorder.applied, [])
        scheduler.activate()
        scheduler.restart(revision: 2) { recorder.applied.append($0) }
        try await waitUntil { debounce.arrivals == 1 }
        debounce.releaseAll()
        try await waitUntil { recorder.applied == [2] }
    }

    func testProductionDebounceAppliesOnlyTheFinalRevisionOfABurst() async throws {
        let scheduler = EditorHighlightScheduler()
        let recorder = ApplyRecorder()
        for revision in 1 ... 50 {
            scheduler.restart(revision: revision) { recorder.applied.append($0) }
        }
        try await waitUntil { !recorder.applied.isEmpty }
        try await Task.sleep(nanoseconds: 5 * MarkdownEditorView.highlightDebounceNanoseconds)
        XCTAssertEqual(recorder.applied, [50])
    }

    private func waitUntil(_ predicate: @escaping () -> Bool) async throws {
        try await EditorFindControllerTestSupport.waitUntil(timeout: 5, predicate: predicate)
    }
}

@MainActor
private final class ApplyRecorder {
    var applied: [Int] = []
    var finishedCancelled: [Int: Bool] = [:]
}

/// Intentionally ignores cancellation until released, like an already-running parse.
@MainActor
private final class ManualGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0
    private(set) var results: [Bool] = []
    private(set) var maximumInFlight = 0

    func wait() async -> Bool {
        arrivals += 1
        await withCheckedContinuation {
            waiters.append($0)
            maximumInFlight = max(maximumInFlight, waiters.count)
        }
        let proceeds = !Task.isCancelled
        results.append(proceeds)
        return proceeds
    }

    func releaseAll() {
        let released = waiters
        waiters = []
        released.forEach { $0.resume() }
    }
}
