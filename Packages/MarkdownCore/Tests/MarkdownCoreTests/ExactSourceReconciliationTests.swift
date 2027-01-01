@testable import MarkdownCore
import XCTest

final class ExactSourceReconciliationTests: XCTestCase {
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

    func testLargeDocumentCommonWindowReconciliationMatchesEdgeUnicodeAndConflictSemantics() {
        let padding = String(repeating: "alpha 繁體中文 🧪 line\n", count: 200)
        let base = "AoldB" + padding + "ColdD"
        let currentPrefix = "A\u{1F9EA}B" + padding + "ColdD"
        let proposedPrefix = "Aold\u{81FA}e\u{0301}B" + padding + "ColdD"
        XCTAssertEqual(
            ExactSourceText.reconciling(base: base, current: currentPrefix, proposed: proposedPrefix),
            "A\u{1F9EA}\u{81FA}e\u{0301}B" + padding + "ColdD"
        )

        let currentTail = "AoldB" + padding + "CnewD"
        let proposedTail = "AoldB" + padding + "Cold!"
        XCTAssertEqual(
            ExactSourceText.reconciling(base: base, current: currentTail, proposed: proposedTail),
            "AoldB" + padding + "Cnew!"
        )

        let conflictingA = "AoldB" + padding + "CXXXD"
        let conflictingB = "AoldB" + padding + "CYYYD"
        XCTAssertNil(ExactSourceText.reconciling(base: base, current: conflictingA, proposed: conflictingB))
    }
}
