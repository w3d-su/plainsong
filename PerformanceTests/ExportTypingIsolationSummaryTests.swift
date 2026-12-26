import XCTest

final class ExportTypingIsolationSummaryTests: XCTestCase {
    func testCancellationComparesTheFirstKeySeparatelyAndRequiresNoWrite() {
        let cancelled = round(outcome: .cancelledWithoutWriting, keys: 1)
        let summary = report(.sameDocument, round: cancelled)
        XCTAssertEqual(summary.comparisons.map(\.stratum), [.firstKeystroke, .afterCancellationKey])
        XCTAssertEqual(summary.comparisons.first?.withoutExport.count, 4)
        XCTAssertEqual(summary.comparisons.last?.duringExport.count, 12)
        XCTAssertEqual(summary.comparisons.last?.withoutExport.count, 12)
        XCTAssertTrue(summary.coveragePasses)
        XCTAssertTrue(summary.isolationPasses)
        XCTAssertTrue(summary.budgetPasses)
        XCTAssertFalse(cancelled.hasExpectedOutcome(for: .secondDocument))
        XCTAssertFalse(round(outcome: .exported, keys: 1).hasExpectedOutcome(for: .sameDocument))
        XCTAssertFalse(round(outcome: .invalid, keys: 1).hasExpectedOutcome(for: .sameDocument))
    }

    func testSlowTeardownFailsEvenWhenOnlyTheFastFirstKeyIsActive() {
        let slow = round(outcome: .cancelledWithoutWriting, keys: 1, following: 20)
        let summary = report(.sameDocument, round: slow)
        XCTAssertTrue(summary.coveragePasses)
        XCTAssertEqual(summary.firstKeystrokeDuringExport.p95, 5)
        XCTAssertEqual(summary.comparisons.last?.duringExport.p95, 20)
        XCTAssertFalse(summary.isolationPasses)
        XCTAssertFalse(summary.budgetPasses)
    }

    func testSecondDocumentMustPublishAndHaveSustainedSamples() {
        let short = report(.secondDocument, round: round(outcome: .exported, keys: 10))
        XCTAssertTrue(short.coveragePasses)
        XCTAssertEqual(short.comparisons.map(\.stratum), [.burstStart, .sustained])
        XCTAssertEqual(short.comparisons.last?.roundsWithDuringSamples, 0)
        XCTAssertFalse(short.isolationPasses)
        XCTAssertFalse(short.budgetPasses)

        let complete = report(.secondDocument, round: round(outcome: .exported, keys: 11))
        XCTAssertTrue(complete.coveragePasses)
        XCTAssertTrue(complete.isolationPasses)
        XCTAssertTrue(complete.budgetPasses)
        XCTAssertEqual(complete.comparisons.last?.roundsWithDuringSamples, 4)
        XCTAssertFalse(round(outcome: .invalid, keys: 11).hasExpectedOutcome(for: .secondDocument))
    }

    func testNoActiveRoundAndFirstKeyAtBudgetCannotPass() {
        let idle = report(.sameDocument, round: round(outcome: .exported, keys: 0))
        XCTAssertFalse(idle.coveragePasses)
        XCTAssertFalse(idle.isolationPasses)
        XCTAssertFalse(idle.budgetPasses)
        let slow = report(.sameDocument, round: round(outcome: .cancelledWithoutWriting, keys: 1, first: 16))
        XCTAssertFalse(slow.isolationPasses)
        XCTAssertFalse(slow.budgetPasses)
    }

    private func report(_ scenario: ExportTypingScenario, round: ExportTypingRound) -> ExportTypingSummary {
        ExportTypingSummary(
            scenario: scenario, product: "html", configuration: "Release", warmExportMilliseconds: 1000,
            rounds: Array(repeating: round, count: 4), windows: []
        )
    }

    private func round(outcome: ExportTypingOutcome, keys: Int, first: Double = 5,
                       following: Double = 5) -> ExportTypingRound
    {
        func sample(position: Int, active: Bool, after: Double = 5) -> ExportTypingSample {
            ExportTypingSample(
                position: position, scheduledMilliseconds: Double(position * 80),
                handlerMilliseconds: active && position == 0 ? first : after, handlerCPUMilliseconds: 4,
                startDelayMilliseconds: 0, exportActiveAtStart: active, exportUntouched: true, duringExport: active
            )
        }
        return ExportTypingRound(
            index: 0, exportFirst: false, offsetMilliseconds: 0,
            withoutExport: (0 ..< 30).map { sample(position: $0, active: false) },
            exportArm: (0 ..< (keys + 3)).map { sample(position: $0, active: $0 < keys, after: following) },
            exportFinishedMilliseconds: Double(keys * 80), outcome: outcome, loadBefore: 1, loadAfter: 1
        )
    }
}
