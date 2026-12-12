import AppKit
@testable import EditorKit
import MarkdownCore
import XCTest

/// The Format ▸ Line Breaks sheet's copy and controls (project-reference.md §6.3).
@MainActor
final class EditorLineBreakConversionSummaryTests: XCTestCase {
    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    private func summary(
        _ operation: LineBreakConversionOperation,
        _ source: String,
        scope: LineBreakConversionScope = .document
    ) -> EditorLineBreakConversionSummary {
        EditorLineBreakConversionSummary(
            conversion: LineBreakConverter.convert(operation, in: source, scope: scope),
            scope: scope,
            source: source
        )
    }

    func testMessagesCountTheConvertedLineBreaks() {
        let plural = summary(.softToHard, "a\nb\nc")
        XCTAssertEqual(plural.messageText, "Convert 2 soft line breaks to hard line breaks?")
        XCTAssertEqual(
            plural.informativeText,
            "Each soft line break in this document gets a backslash (\\) at the end of its line."
        )

        let single = summary(.hardToSoft, "a\\\nb\nc", scope: .selection(NSRange(location: 0, length: 3)))
        XCTAssertTrue(single.isSelection)
        XCTAssertEqual(single.messageText, "Convert 1 hard line break to a soft line break?")
        XCTAssertEqual(
            single.informativeText,
            "The hard line break in the selection loses its trailing backslash or spaces."
        )

        let paragraphs = summary(.softToParagraphs, "a\nb\nc")
        XCTAssertEqual(paragraphs.messageText, "Convert 2 soft line breaks to paragraph breaks?")
        XCTAssertEqual(
            paragraphs.informativeText,
            "A blank line goes in at each soft line break in this document, so each line starts a new paragraph."
        )
    }

    func testNothingToConvertSaysSo() {
        let empty = summary(.hardToSoft, "a\nb")
        XCTAssertFalse(empty.confirmsConversion)
        XCTAssertEqual(empty.messageText, "No hard line breaks to convert")
        XCTAssertEqual(empty.informativeText, "Nothing in this document will change.")
        XCTAssertEqual(empty.skippedLineDescriptions, [])
    }

    func testSkippedLineBreaksAreListedWithTheirLineAndReason() {
        // The engine's own example: a break inside a code span and one before an ordered
        // list marker the new paragraph would start.
        let source = "`a\nb`\nc\n2. d\ne"
        let skipped = summary(.softToParagraphs, source)
        XCTAssertEqual(skipped.convertedCount, 2)
        XCTAssertEqual(skipped.skippedLines, [
            .init(lineNumber: 1, reason: .inlineSyntax),
            .init(lineNumber: 3, reason: .blockStructure),
        ])
        XCTAssertTrue(skipped.informativeText.hasSuffix(" 2 line breaks will stay as they are:"))
        XCTAssertEqual(skipped.skippedLineDescriptions, [
            "Line 1: inside or next to inline syntax such as code, math, HTML, a link or emphasis",
            "Line 3: converting it would start or end a block such as a list item, quote or heading",
        ])

        let none = summary(.softToHard, "a *\nb*")
        XCTAssertFalse(none.confirmsConversion)
        XCTAssertEqual(none.informativeText, "Nothing in this document will change. 1 line break can’t be converted:")
    }

    func testLineNumbersCountEachLineEndingOnce() {
        let source = "a\r\nb\rc\nd"
        XCTAssertEqual(
            EditorLineBreakConversionSummary.lineNumbers(for: [7, 1, 4, 0], in: source),
            [4, 1, 2, 1]
        )
        XCTAssertEqual(EditorLineBreakConversionSummary.lineNumbers(for: [], in: source), [])
    }

    func testAlertOffersConvertAndCancelOrOnlyOK() throws {
        let alert = EditorLineBreakConversionAlertPresenter.makeAlert(summary(.softToParagraphs, "`a\nb`\nc\n2. d\ne"))
        XCTAssertEqual(alert.buttons.map(\.title), ["Convert", "Cancel"])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Convert is the default button")
        XCTAssertEqual(alert.alertStyle, .informational)
        let list = try XCTUnwrap((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        XCTAssertEqual(list.string.components(separatedBy: "\n").count, 2)
        XCTAssertFalse(list.isEditable)

        let empty = EditorLineBreakConversionAlertPresenter.makeAlert(summary(.hardToSoft, "a\nb"))
        XCTAssertEqual(empty.buttons.map(\.title), ["OK"])
        XCTAssertNil(empty.accessoryView)
    }

    func testShortListsFitWrappedReasonsInLightAndDarkAppearances() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            for source in ["`a\nb`", "`a\nb`\nc\n2. d\ne"] {
                let alert = EditorLineBreakConversionAlertPresenter.makeAlert(summary(.softToParagraphs, source))
                alert.window.appearance = NSAppearance(named: name)
                alert.layout()
                let scroll = try XCTUnwrap(alert.accessoryView as? NSScrollView)
                let list = try XCTUnwrap(scroll.documentView as? NSTextView)
                let layout = try XCTUnwrap(list.layoutManager)
                let container = try XCTUnwrap(list.textContainer)
                layout.ensureLayout(for: container)
                let height = ceil(layout.usedRect(for: container).height) + 2 * list.textContainerInset.height
                XCTAssertGreaterThanOrEqual(scroll.frame.height, 48)
                XCTAssertGreaterThanOrEqual(scroll.contentSize.height, height)
                XCTAssertEqual(list.frame.width, scroll.contentSize.width)
            }
        }
    }

    func testLongListsBoundLayoutButReportAllSkips() throws {
        for count in [100, 101, 2000] {
            let source = String(repeating: "`a\nb`\n\n", count: count)
            let summary = summary(.softToHard, source)
            XCTAssertTrue(summary.informativeText.contains("\(count) line breaks can’t be converted"))
            XCTAssertEqual(summary.skippedLines.count, 100)
            XCTAssertEqual(summary.skippedLines.last?.lineNumber, 298)
            let alert = EditorLineBreakConversionAlertPresenter.makeAlert(summary)
            let scroll = try XCTUnwrap(alert.accessoryView as? NSScrollView)
            let list = try XCTUnwrap(scroll.documentView as? NSTextView)
            XCTAssertEqual(scroll.frame.height, 160)
            XCTAssertGreaterThan(list.frame.height, scroll.contentSize.height)
            let rows = list.string.components(separatedBy: "\n")
            XCTAssertEqual(rows.count, count == 100 ? 100 : 101)
            if count > 100 {
                let tail = count == 101 ? "… and 1 more skipped line break" : "… and 1900 more skipped line breaks"
                XCTAssertEqual(rows.last, tail)
            }
        }
    }

    func testTheRealSheetConvertsOnConvertAndReturnsFocus() async throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        XCTAssertTrue(fixture.coordinator.lineBreakConversionPresenter is EditorLineBreakConversionAlertPresenter)
        let outcomes = LineBreakConversionOutcomeBox()
        fixture.coordinator
            .performLineBreakConversion(.softToHard, in: fixture.textView) { outcomes.outcomes.append($0) }

        try await EditorFindControllerTestSupport.waitUntil(timeout: 5) { fixture.window.attachedSheet != nil }
        let sheet = try XCTUnwrap(fixture.window.attachedSheet)
        let convert = try XCTUnwrap(Self.button(titled: "Convert", in: sheet.contentView))
        convert.performClick(nil)
        try await EditorFindControllerTestSupport.waitUntil(timeout: 5) { !outcomes.outcomes.isEmpty }

        XCTAssertEqual(EditorLineBreakConversionTestSupport.convertedCount(outcomes.last), 1)
        XCTAssertEqual(fixture.model.source, "one\\\ntwo")
        XCTAssertNil(fixture.window.attachedSheet)
        XCTAssertTrue(fixture.window.firstResponder === fixture.textView)
    }

    func testTheRealSheetCancelsOnEscape() async throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let outcomes = LineBreakConversionOutcomeBox()
        fixture.coordinator
            .performLineBreakConversion(.softToHard, in: fixture.textView) { outcomes.outcomes.append($0) }

        try await EditorFindControllerTestSupport.waitUntil(timeout: 5) { fixture.window.attachedSheet != nil }
        let sheet = try XCTUnwrap(fixture.window.attachedSheet)
        let cancel = try XCTUnwrap(Self.button(titled: "Cancel", in: sheet.contentView))
        XCTAssertEqual(cancel.keyEquivalent, "\u{1b}", "Escape cancels")
        cancel.performClick(nil)
        try await EditorFindControllerTestSupport.waitUntil(timeout: 5) { !outcomes.outcomes.isEmpty }

        XCTAssertEqual(outcomes.last, .cancelled)
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertTrue(fixture.window.firstResponder === fixture.textView)
    }

    private static func button(titled title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title {
            return button
        }
        for subview in view.subviews {
            if let match = button(titled: title, in: subview) {
                return match
            }
        }
        return nil
    }
}
