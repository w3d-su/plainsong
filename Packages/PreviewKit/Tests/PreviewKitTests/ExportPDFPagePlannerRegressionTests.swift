import CoreGraphics
@testable import PreviewKit
import XCTest

final class ExportPDFPagePlannerRegressionTests: XCTestCase {
    private typealias Planner = ExportPDFPagePlanner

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
