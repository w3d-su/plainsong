import CoreGraphics
@testable import PreviewKit
import XCTest

final class ExportPDFPagePlannerRegressionTests: XCTestCase {
    private typealias Planner = ExportPDFPagePlanner

    func testPrintAbsorbsFractionalRemainderAtPaperHeight() throws {
        for end: CGFloat in [1032.2, 1032.5] {
            let size = CGSize(width: 800, height: end)
            let rows = [Planner.Span(minY: 0, maxY: 900), Planner.Span(minY: 1031.8, maxY: end)]
            for spans in [rows, []] {
                let painted = spans.isEmpty ? nil : end
                let plan = try Planner.plan(
                    contentSize: size, baselineWidth: 800, unsplittable: spans,
                    widthExtents: [], targetAspect: 1.29, paintedBottom: painted
                )
                XCTAssertEqual(plan.pages.map(\.rect.maxY), [end])
                ExportPDFPagePlannerTests.assertPlanInvariants(
                    plan, contentSize: size, baselineWidth: 800, unsplittable: spans,
                    aspect: 1.29, paintedBottom: painted
                )
            }
        }
    }

    func testPaintedRoundingDoesNotCreateAPageOrMoveTheLastRow() throws {
        let pdf = try Planner.plan(
            contentSize: CGSize(width: 800, height: 14400.0001), baselineWidth: 800,
            unsplittable: [.init(minY: 0, maxY: 14400)], widthExtents: [], paintedBottom: 14400.0001
        )
        XCTAssertEqual(pdf.pages.map(\.rect.maxY), [14400])
        let printPlan = try Planner.plan(
            contentSize: CGSize(width: 800, height: 1032.0001), baselineWidth: 800,
            unsplittable: [.init(minY: 0, maxY: 1000), .init(minY: 1000, maxY: 1032)],
            widthExtents: [], targetAspect: 1.29, paintedBottom: 1032.0001
        )
        XCTAssertEqual(printPlan.pages.map(\.rect.maxY), [1032.0001])
    }

    func testPaintedTailRoundingAfterAFullTailPage() throws {
        let plan = try Planner.plan(
            contentSize: CGSize(width: 800, height: 28800.0001), baselineWidth: 800,
            unsplittable: [.init(minY: 0, maxY: 14400)], widthExtents: [], paintedBottom: 28800.0001
        )
        XCTAssertEqual(plan.pages.map(\.rect.maxY), [14400, 28800])
    }

    func testPDFKeepsFractionalEndWithinHardLimit() throws {
        let size = CGSize(width: 800, height: 14400.25)
        let rows = [Planner.Span(minY: 0, maxY: 14000), Planner.Span(minY: 14000, maxY: size.height)]
        for spans in [rows, []] {
            let plan = try Planner.plan(
                contentSize: size, baselineWidth: 800, unsplittable: spans, widthExtents: []
            )
            ExportPDFPagePlannerTests.assertPlanInvariants(
                plan, contentSize: size, baselineWidth: 800, unsplittable: spans
            )
            XCTAssertTrue(plan.pages.allSatisfy { $0.rect.height > 0.5 && $0.rect.height <= Planner.maximumSide })
        }
    }

    func testHardBudgetFallbackClipsRowToDocumentEnd() throws {
        let plan = try Planner.plan(
            contentSize: CGSize(width: 320_000, height: 2700), baselineWidth: 800,
            unsplittable: [.init(minY: 1000, maxY: 3000)],
            widthExtents: [.init(minY: 0, maxY: 1000, maxX: 320_000)], targetAspect: 1.29
        )
        XCTAssertEqual(plan.pages.map(\.rect.maxY), [2700])
    }

    func testGapSplitAndFallbackStopAtTheWideRun() throws {
        for limit: CGFloat in [1000, 14399.875] {
            let row = Planner.Span(minY: limit + 0.25, maxY: limit + 14400.25)
            let plan = try Planner.plan(
                contentSize: CGSize(width: 1200, height: row.maxY), baselineWidth: 800,
                unsplittable: [.init(minY: 0, maxY: 100), row],
                widthExtents: [.init(minY: limit, maxY: row.maxY, maxX: 1200)], targetAspect: 1
            )
            XCTAssertEqual(plan.pages.first?.rect.maxY, limit)
            XCTAssertEqual(plan.pages.last?.rect.minY, row.minY)
        }
    }

    func testSnappingCanReverseWideRunStarts() throws {
        let plan = try Planner.plan(
            contentSize: CGSize(width: 1200, height: 1100), baselineWidth: 800,
            unsplittable: [.init(minY: 0, maxY: 900), .init(minY: 1000, maxY: 1100)],
            widthExtents: [
                .init(minY: 1000.2, maxY: 1000.4, maxX: 1200),
                .init(minY: 1000.6, maxY: 1050, maxX: 1200),
            ], targetAspect: 1.29
        )
        XCTAssertEqual(plan.pages.map(\.rect.maxY), [1000, 1100])
    }

    func testThinOpeningRuleOnAShortPaperAspectStillMakesProgress() throws {
        let plan = try Planner.plan(
            contentSize: CGSize(width: 10, height: 3), baselineWidth: 10,
            unsplittable: [.init(minY: 0, maxY: 0.25), .init(minY: 1, maxY: 3)],
            widthExtents: [], targetAspect: 0.02
        )
        XCTAssertEqual(plan.pages.first?.rect.minY, 0)
        XCTAssertEqual(plan.pages.last?.rect.maxY, 3)
    }

    func testGapOwnershipCannotReachAcrossTheRowAtTheBreak() throws {
        let spans = [
            Planner.Span(minY: 0, maxY: 100),
            Planner.Span(minY: 200, maxY: 1200),
            Planner.Span(minY: 1300, maxY: 15500),
        ]
        let size = CGSize(width: 800, height: 15500)
        let plan = try Planner.plan(
            contentSize: size, baselineWidth: 800, unsplittable: spans, widthExtents: [], targetAspect: 1
        )
        ExportPDFPagePlannerTests.assertBreaksAreSafe(plan, unsplittable: spans)
        ExportPDFPagePlannerTests.assertPlanInvariants(
            plan, contentSize: size, baselineWidth: 800, unsplittable: spans, aspect: 1
        )
        XCTAssertEqual(plan.pages.map(\.rect.maxY), [200, 1200, 15500])
    }

    func testHardCaptureLimitsDoNotIncludeTheBreakTolerance() {
        for width: CGFloat in [800, 80000] {
            let capture = Planner.captureWidth(for: width, contentWidth: width)
            let hard = min(Planner.maximumSide, Planner.captureAreaBudget / capture)
            let height = hard + 0.25
            let expected = height > Planner.maximumSide
                ? ExportPDFCaptureError.oversizeAtomicBox(heightPoints: height)
                : .oversizeCaptureArea(widthPoints: capture, heightPoints: height)
            for trailing: CGFloat in [0, 100] {
                XCTAssertThrowsError(try Planner.plan(
                    contentSize: CGSize(width: width, height: height + trailing), baselineWidth: 800,
                    unsplittable: [.init(minY: 0, maxY: height)],
                    widthExtents: [.init(minY: 0, maxY: height + trailing, maxX: width)]
                )) { error in
                    XCTAssertEqual(error as? ExportPDFCaptureError, expected)
                }
            }
        }
    }

    func testPaintedTailDoesNotRepeatAFractionalStripOfThePreviousPage() throws {
        let plan = try Planner.plan(
            contentSize: CGSize(width: 800, height: 2024), baselineWidth: 800,
            unsplittable: [.init(minY: 0, maxY: 400), .init(minY: 559.875, maxY: 1990)],
            widthExtents: [], targetAspect: 0.7, paintedBottom: 2000, bottomInset: 24
        )
        XCTAssertEqual(plan.pages.count, 2)
        XCTAssertEqual(plan.pages.first?.rect.maxY, 559.875)
        XCTAssertEqual(plan.pages.last?.rect.minY, 559.875)
        XCTAssertEqual(plan.pages.last?.rect.maxY, 2000)
    }

    func testUnrepresentableStalePageCountFailsWithoutTrapping() {
        XCTAssertThrowsError(try Planner.plan(
            contentSize: CGSize(width: 800, height: CGFloat.greatestFiniteMagnitude), baselineWidth: 800,
            unsplittable: [.init(minY: 0, maxY: 100)], widthExtents: [], paintedBottom: 100
        )) { error in
            XCTAssertEqual(error as? ExportPDFCaptureError, .geometryUnstable)
        }
    }

    func testNestedWidthsRemainActiveAcrossPagesAfterShorterExtentsEnd() throws {
        let spans = (0 ..< 500).map { index -> Planner.Span in
            let top = CGFloat(index * 100)
            return Planner.Span(minY: top, maxY: top + 100)
        }
        let extents = spans.enumerated().map { index, span in
            Planner.WidthExtent(minY: span.minY, maxY: span.maxY, maxX: index == 0 ? 7000 : 1200)
        }
        let plan = try Planner.plan(
            contentSize: CGSize(width: 7000, height: 50000), baselineWidth: 800,
            unsplittable: spans.reversed(),
            widthExtents: extents.reversed() + [.init(minY: 0, maxY: 30000, maxX: 4000)]
        )
        XCTAssertEqual(plan.pages.map(\.rect.width), [7000, 4000, 4000, 1200])
    }

    func testSeed551550976DoesNotEmitTheLeadingGapAsABlankPage() throws {
        let seed = 551_550_976
        let spans = [
            ExportPDFPagePlanner.Span(minY: 0, maxY: 40),
            ExportPDFPagePlanner.Span(minY: 172, maxY: 10851.6396812749),
            ExportPDFPagePlanner.Span(minY: 10866.6396812749, maxY: 20076.225798113388),
        ]
        let extents = [
            ExportPDFPagePlanner.WidthExtent(
                minY: 172, maxY: 10851.6396812749, maxX: 50000
            ),
            ExportPDFPagePlanner.WidthExtent(
                minY: 10866.6396812749, maxY: 20076.225798113388, maxX: 58000
            ),
        ]
        let plan = try ExportPDFPagePlanner.plan(
            contentSize: CGSize(width: 58000, height: 20713.225798113388),
            baselineWidth: 800,
            unsplittable: spans,
            widthExtents: extents,
            targetAspect: 1.29
        )

        var previousBottom: CGFloat = 0
        for page in plan.pages {
            let rect = page.rect
            XCTAssertGreaterThanOrEqual(rect.minY, previousBottom - 0.5, "seed \(seed)")
            if rect.minY > previousBottom + 0.5 {
                XCTAssertFalse(
                    spans.contains {
                        $0.minY < rect.minY - 0.5 && $0.maxY > previousBottom + 0.5
                    },
                    "seed \(seed): uncovered strip contains content"
                )
            }
            XCTAssertTrue(
                spans.contains {
                    $0.minY < rect.maxY - 0.5 && $0.maxY > rect.minY + 0.5
                },
                "seed \(seed): blank page \(rect)"
            )
            previousBottom = rect.maxY
        }
    }
}
