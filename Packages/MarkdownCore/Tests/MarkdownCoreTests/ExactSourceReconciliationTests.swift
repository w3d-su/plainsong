@testable import MarkdownCore
import XCTest

final class ExactSourceReconciliationTests: XCTestCase {
    func testRepeatedBoundaryCanChangeWhichSourceUnitSurvivesAReplacement() {
        for (left, right) in [
            ("ABxyCD!", "ABwBzCD!"),
            ("ABx1yCD!", "ABwB1zCD!"),
            ("ABx1yCD!", "ABw1CzCD!"),
        ] {
            for (base, proposal) in [(left, right), (right, left)] {
                XCTAssertNil(ExactSourceText.reconciling(base: base, current: String(base.dropLast()) + "?",
                                                         proposed: proposal))
            }
        }
    }

    func testForwardMergeAppliesAnInsertionAtEachEndOfAReplacementAndSharedEditOnce() {
        let base = "AXBYCZ"
        XCTAssertEqual(ExactSourceText.reconciling(base: base, current: "A1XB2YC!",
                                                   proposed: "AxBYC!"), "A1xB2YC!")
        XCTAssertEqual(ExactSourceText.reconciling(base: base, current: "A1XB2YC!",
                                                   proposed: "AXbYC!"), "A1Xb2YC!")
        XCTAssertNil(ExactSourceText.reconciling(base: base, current: "A1XB2YC!", proposed: "AXBTYC!"))
    }

    func testRepeatedBoundaryInsideSingleGapMakesInsertionAndDeletionAmbiguous() {
        for (short, long) in [("abZ!", "abxxbZ!"), ("abZ!", "abxZxZ!")] {
            for (base, proposal) in [(short, long), (long, short)] {
                let current = String(base.dropLast()) + "?"
                XCTAssertNil(ExactSourceText.reconciling(base: base, current: current, proposed: proposal))
            }
        }
    }

    func testSingleGapHonorsExistingAlignmentBudget() {
        let prefix = String(repeating: "a", count: 1000)
        let suffix = String(repeating: "z", count: 1000)
        let base = prefix + suffix + "!"
        let current = prefix + suffix + "?"
        for count in [999, 1000] {
            let inserted = prefix + String(repeating: "x", count: count) + suffix
            let result = ExactSourceText.reconciling(base: base, current: current, proposed: inserted + "!")
            XCTAssertEqual(result, count == 999 ? inserted + "?" : nil)
        }
    }

    func testEqualLengthShiftAtMinimumReplacementBudget() {
        // Distance two needs five columns and one row each for the suffix and origin.
        for count in [799_998, 799_999] {
            let shared = String(repeating: "x", count: count - 1)
            let base = "a" + shared
            let proposal = shared + "b"
            let merged = ExactSourceText.reconciling(base: base + "!", current: base + "?", proposed: proposal + "!")
            XCTAssertEqual(merged, count == 799_998 ? proposal + "?" : nil)
        }
    }

    func testReplacementAroundOneRetainedUnitHonorsTheAlignmentBudget() {
        let prefix = String(repeating: "p", count: 1200)
        let suffix = String(repeating: "s", count: 1200)
        for count in [446, 447] {
            func changed(_ unit: String) -> String {
                prefix + String(repeating: unit, count: count / 2) + "M" +
                    String(repeating: unit, count: count - count / 2) + suffix
            }
            let base = changed("a"), proposal = changed("x")
            let merged = ExactSourceText.reconciling(base: base + "!", current: base + "?", proposed: proposal + "!")
            XCTAssertEqual(merged, count == 446 ? proposal + "?" : nil)
        }
    }

    func testAmbiguousMiddleAlignmentRefusesAProposalWithUniquelyMatchedEnds() {
        XCTAssertNil(ExactSourceText.reconciling(base: "left-ab-right!", current: "left-ab-right?",
                                                 proposed: "left-ba-right!"))
        XCTAssertEqual(ExactSourceText.reconciling(base: "left-a1b2-right!", current: "left-a1b2-right?",
                                                   proposed: "left-X1Y2-right!"), "left-X1Y2-right?")
    }

    func testNonOverlappingPrefixAndMarkedTextEditsAreBothPreservedExactlyOnce() {
        let base = "body: "
        let current = "remote body: "
        let proposed = "body: 臺e\u{0301}🧪"

        let reconciled = ExactSourceText.reconciling(
            base: base,
            current: current,
            proposed: proposed
        )

        XCTAssertEqual(Array(reconciled?.utf16 ?? "".utf16), Array("remote body: 臺e\u{0301}🧪".utf16))
    }

    func testSeveralAcceptedCurrentEditsReconcileWithADistantProposal() {
        let reconciled = ExactSourceText.reconciling(
            base: "alpha beta gamma",
            current: "ALPHA beta gamma!",
            proposed: "alpha BETA gamma"
        )

        XCTAssertEqual(reconciled, "ALPHA BETA gamma!")
    }

    func testPrefixInsertionDoesNotDriftIntoRepeatedCharactersWhenProposalAppends() {
        let base = "A composition: "
        XCTAssertEqual(
            ExactSourceText.reconciling(
                base: base,
                current: "remote " + base,
                proposed: base + "臺e\u{0301}🧪"
            ),
            "remote " + base + "臺e\u{0301}🧪"
        )
    }

    func testOverlappingStaleReplacementIsRejectedInsteadOfOverwritingCurrentSource() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "alpha beta",
            current: "alpha current",
            proposed: "alpha proposed"
        ))
    }

    func testOverlappingWordReplacementIsNotMistakenForBoundaryInsertion() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "prefix target suffix",
            current: "prefix current suffix",
            proposed: "prefix proposed suffix"
        ))
    }

    func testDuplicateAcceptedEditAppearsOnlyOnce() {
        XCTAssertEqual(
            ExactSourceText.reconciling(
                base: "source",
                current: "source!",
                proposed: "source!"
            ),
            "source!"
        )
    }

    func testInsertionAtReplacementLowerBoundaryMergesBeforeReplacement() {
        let reconciled = ExactSourceText.reconciling(
            base: "A\u{1F9EA}B",
            current: "AoldB",
            proposed: "Ae\u{0301}\u{1F9EA}B"
        )

        XCTAssertEqual(
            Array(reconciled?.utf16 ?? "".utf16),
            Array("Ae\u{0301}oldB".utf16)
        )
    }

    func testInsertionAtReplacementUpperBoundaryMergesAfterReplacement() {
        let reconciled = ExactSourceText.reconciling(
            base: "Ae\u{0301}B",
            current: "A\u{1F9EA}B",
            proposed: "Ae\u{0301}\u{81FA}B"
        )

        XCTAssertEqual(
            Array(reconciled?.utf16 ?? "".utf16),
            Array("A\u{1F9EA}\u{81FA}B".utf16)
        )
    }

    func testInsertionStrictlyInsideReplacementStillConflicts() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "AoldB",
            current: "A\u{1F9EA}B",
            proposed: "Ao\u{4E2D}ldB"
        ))
    }

    func testRepeatedSourceInsertionWithAmbiguousOffsetIsRejected() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "aaaa",
            current: "aaaaa",
            proposed: "baaa"
        ))
    }

    func testAmbiguousProposalAlignmentIsAlsoRejected() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "aaaa",
            current: "baaa",
            proposed: "aaaaa"
        ))
    }

    func testDifferentMinimalAlignmentsAreRejected() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "ab",
            current: "ba",
            proposed: "aB"
        ))
    }

    func testMultiUnitRepeatedInsertionAlignmentIsRejected() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "abx",
            current: "ababx",
            proposed: "zbx"
        ))
    }

    func testSplitRepeatedInsertionAlignmentIsRejected() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "a",
            current: "baa",
            proposed: "A"
        ))
    }

    func testIndependentInsertionsIntoEmptyBaseConflictWithoutCrashing() {
        XCTAssertNil(ExactSourceText.reconciling(
            base: "",
            current: "current",
            proposed: "proposed"
        ))
    }

    func testUniquePrefixInsertionStillMergesWithDistantReplacement() {
        XCTAssertEqual(ExactSourceText.reconciling(
            base: "abcd",
            current: "xabcd",
            proposed: "abYd"
        ), "xabYd")
    }
}
