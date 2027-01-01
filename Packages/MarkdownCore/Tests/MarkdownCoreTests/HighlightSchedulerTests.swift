@testable import MarkdownCore
import XCTest

@MainActor
final class HighlightSchedulerTests: XCTestCase {
    func testRestartRunsLatestDebouncedRequest() async {
        let scheduler = HighlightScheduler(debounce: {
            try? await Task.sleep(nanoseconds: 10_000_000)
            return !Task.isCancelled
        })
        var applied: [String] = []
        let finished = expectation(description: "final request applied")

        scheduler.restart { _ in applied.append("first") }
        scheduler.restart { _ in applied.append("second") }
        scheduler.restart { epoch in
            XCTAssertEqual(epoch, scheduler.epoch)
            applied.append("third")
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 2.0)
        XCTAssertEqual(applied, ["third"])
    }

    func testCancelBumpsEpochDropsWorkAndBlocksUntilActivate() async {
        let scheduler = HighlightScheduler(debounce: { true })
        var calls = 0

        scheduler.restart { _ in calls += 1 }
        scheduler.cancel()
        XCTAssertEqual(scheduler.epoch, 1)

        // While cancelled/inactive, restart is ignored.
        scheduler.restart { _ in calls += 1 }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(calls, 0)

        // Activating allows subsequent restarts to run with the bumped epoch.
        let finished = expectation(description: "runs after activate")
        var observedEpoch: UInt64?
        scheduler.activate()
        scheduler.restart { epoch in
            observedEpoch = epoch
            calls += 1
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 2.0)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(observedEpoch, 1)
    }

    func testInvalidateInFlightBumpsEpochWhileStayingActive() async {
        let scheduler = HighlightScheduler(debounce: {
            try? await Task.sleep(nanoseconds: 15_000_000)
            return !Task.isCancelled
        })
        var epochs: [UInt64] = []
        let finished = expectation(description: "replacement parse applied")

        scheduler.restart { epoch in epochs.append(epoch) }
        scheduler.invalidateInFlight()
        XCTAssertEqual(scheduler.epoch, 1)

        scheduler.restart { epoch in
            epochs.append(epoch)
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 2.0)
        XCTAssertEqual(epochs, [1])
    }

    func testDebounceReturningFalseSkipsApply() async {
        let scheduler = HighlightScheduler(debounce: { false })
        var applied = false

        scheduler.restart { _ in applied = true }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(applied)
    }

    func testRestartSupersedesInFlightApplyAndCoalescesQueue() async {
        let scheduler = HighlightScheduler(debounce: { true })
        let startedFirst = expectation(description: "first started")
        let finishedLatest = expectation(description: "latest finished")
        var log: [String] = []

        scheduler.restart { _ in
            log.append("first-start")
            startedFirst.fulfill()
            try? await Task.sleep(nanoseconds: 40_000_000)
            if !Task.isCancelled { log.append("first-end") }
        }

        await fulfillment(of: [startedFirst], timeout: 2.0)
        scheduler.restart { _ in log.append("second") }
        scheduler.restart { _ in
            log.append("third")
            finishedLatest.fulfill()
        }

        await fulfillment(of: [finishedLatest], timeout: 2.0)
        XCTAssertTrue(log.contains("first-start"))
        XCTAssertFalse(log.contains("second"))
        XCTAssertEqual(log.last, "third")
    }
}
