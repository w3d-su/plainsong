import CoreGraphics
import Foundation
@testable import MarkdownCore
import XCTest

final class SharedEditorPrimitivesTests: XCTestCase {
    func testLineNumberGutterDigitsMinimumAndHysteresis() {
        XCTAssertEqual(LineNumberGutterDigits.required(forLineCount: 0), 3)
        XCTAssertEqual(LineNumberGutterDigits.required(forLineCount: 999), 3)
        XCTAssertEqual(LineNumberGutterDigits.required(forLineCount: 1000), 4)
        XCTAssertEqual(LineNumberGutterDigits.required(forLineCount: 100_000), 6)

        // Hysteresis holds 4 digits at 950 and 900, shrinking back to 3 only below 900.
        XCTAssertEqual(LineNumberGutterDigits.shrinkThreshold(below: 4), 900)
        XCTAssertEqual(LineNumberGutterDigits.next(forLineCount: 1000, current: 3), 4)
        XCTAssertEqual(LineNumberGutterDigits.next(forLineCount: 950, current: 4), 4)
        XCTAssertEqual(LineNumberGutterDigits.next(forLineCount: 900, current: 4), 4)
        XCTAssertEqual(LineNumberGutterDigits.next(forLineCount: 899, current: 4), 3)
        XCTAssertEqual(LineNumberGutterDigits.next(forLineCount: 10, current: nil), 3)
    }

    func testLineNumberGutterLayoutComputesLabelsAndCurrentLines() {
        let index = SourceLineIndex(text: "alpha\nbeta\n")
        let fragments = [
            LineNumberGutterLayout.Fragment(
                location: 0,
                firstLine: .init(frame: CGRect(x: 0, y: 0, width: 100, height: 18), baseline: 14)
            ),
            // Wrapped continuation fragment inside line 1 is skipped (not a line start).
            LineNumberGutterLayout.Fragment(
                location: 3,
                firstLine: .init(frame: CGRect(x: 0, y: 18, width: 100, height: 18), baseline: 32)
            ),
            LineNumberGutterLayout.Fragment(
                location: 6,
                firstLine: .init(frame: CGRect(x: 0, y: 36, width: 100, height: 18), baseline: 50),
                bodyFrame: CGRect(x: 0, y: 36, width: 120, height: 20),
                extraLine: .init(frame: CGRect(x: 0, y: 56, width: 100, height: 18), baseline: 70)
            ),
        ]

        let labels = LineNumberGutterLayout.labels(
            for: fragments,
            lineIndex: index,
            selection: NSRange(location: 7, length: 4)
        )
        XCTAssertEqual(labels.map(\.number), [1, 2, 3])
        XCTAssertEqual(labels.map(\.isCurrent), [false, true, false])
        XCTAssertEqual(labels[1].frame, CGRect(x: 0, y: 36, width: 120, height: 20))
        XCTAssertEqual(labels[2].baseline, 70)
    }

    func testHighlightViewportWindowPaddingAndRequestTracking() {
        var window = HighlightViewportWindow()
        XCTAssertFalse(window.update(NSRange(location: NSNotFound, length: 10)))
        XCTAssertFalse(window.update(NSRange(location: 0, length: 0)))

        XCTAssertTrue(window.update(NSRange(location: 2000, length: 2000)))
        let padded = HighlightViewportWindow.padded(NSRange(location: 2000, length: 2000))
        XCTAssertEqual(padded, NSRange(location: 976, length: 4048))

        window.didBeginRequest(range: padded)
        // Scrolling within the padded window does not require a new request.
        XCTAssertFalse(window.update(NSRange(location: 2200, length: 2000)))
        // Identical range returns false.
        XCTAssertFalse(window.update(NSRange(location: 2200, length: 2000)))
        // Scrolling past the padded end triggers a new request.
        XCTAssertTrue(window.update(NSRange(location: 4000, length: 2000)))
        window.didComplete(range: HighlightViewportWindow.padded(NSRange(location: 4000, length: 2000)))
        XCTAssertEqual(window.requestedRange, NSRange(location: 2976, length: 4048))
    }

    func testFrontmatterExportTitleExtractsTrimmedValidTitles() {
        XCTAssertEqual(Frontmatter.exportTitle(from: "---\ntitle: Hello World\n---\nBody"), "Hello World")
        XCTAssertNil(Frontmatter.exportTitle(from: "---\ntitle: \"   \"\n---\nBody"))
        XCTAssertNil(Frontmatter.exportTitle(from: "---\ndraft: true\n---\nBody"))
        XCTAssertNil(Frontmatter.exportTitle(from: "---\ntitle: Unclosed\n"))
        XCTAssertNil(Frontmatter.exportTitle(from: "# No frontmatter"))
    }
}
