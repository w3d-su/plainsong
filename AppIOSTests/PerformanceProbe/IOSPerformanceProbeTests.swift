@testable import PlainsongIOS
import PreviewKit
import QuartzCore
import UIKit
import XCTest

@MainActor
final class IOSPerformanceProbeTests: XCTestCase {
    func testSummaryUsesNearestRankSoEveryValueWasMeasured() throws {
        let hundred = try XCTUnwrap(IOSPerformanceSummary.of((1 ... 100).map(Double.init).reversed()))
        XCTAssertEqual(hundred, IOSPerformanceSummary(count: 100, median: 50, p95: 95, maximum: 100))
        let sixty = try XCTUnwrap(IOSPerformanceSummary.of((1 ... 60).map(Double.init)))
        XCTAssertEqual(sixty.p95, 57)
        XCTAssertEqual(
            IOSPerformanceSummary.of([4.5]),
            IOSPerformanceSummary(count: 1, median: 4.5, p95: 4.5, maximum: 4.5)
        )
        XCTAssertNil(IOSPerformanceSummary.of([]))
    }

    func testCaretOffsetsStayOnLineAndCharacterBoundaries() {
        let text = "# Title\n\nfirst 👨‍👩‍👧 line\nsecond line\nthird line\n"
        let source = text as NSString
        XCTAssertEqual(IOSPerformanceProbe.caretOffset(.start, in: text), 0)
        XCTAssertEqual(IOSPerformanceProbe.caretOffset(.end, in: text), source.length)
        let middle = IOSPerformanceProbe.caretOffset(.middle, in: text)
        XCTAssertEqual(source.lineRange(for: NSRange(location: middle, length: 0)).location, middle)
        XCTAssertTrue(middle > 0 && middle < source.length)
        XCTAssertEqual(IOSPerformanceProbe.caretOffset(.middle, in: ""), 0)
    }

    func testReportNamesEveryReasonARunCannotBeUsed() {
        var report = makeReport(samples: 60)
        report.summarize()
        XCTAssertTrue(report.isAdmissible, "\(report.inadmissibleReasons)")

        report = makeReport(samples: 59)
        report.environment.buildConfiguration = "Debug"
        report.environment.lowPowerMode = true
        report.environment.thermalStateAtEnd = "serious"
        report.documentRestored = false
        report.summarize()
        XCTAssertEqual(report.inadmissibleReasons.count, 5)
        XCTAssertFalse(report.isAdmissible)
    }

    func testBudgetsCompareP95AndSkipMetricsWithoutSamples() throws {
        var report = makeReport(samples: 60, commit: 20, highlight: nil)
        report.summarize()
        XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit"])
        XCTAssertEqual(report.budgets.first?.withinBudget, false)
        XCTAssertEqual(report.highlightMissing, 60)
        XCTAssertNil(report.previewRender)

        let decoded = try JSONDecoder.iso8601.decode(IOSPerformanceReport.self, from: report.encodedJSON())
        XCTAssertEqual(decoded.typing, report.typing)
        XCTAssertEqual(decoded.budgets, report.budgets)
    }

    func testVisiblePreviewUsesRenderP95AndStrictBudgetBoundaries() throws {
        var report = makeReport(samples: 60, commit: 16, highlight: 50)
        report.environment.previewWasVisible = true
        report.summarize()
        XCTAssertNil(report.previewRender)
        XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit", "visible highlight"])

        for milliseconds in [99.99, 100, 100.01] {
            report.preview = (0 ..< 20).map { index in
                previewSample(index: index, milliseconds: index == 19 ? 400 : milliseconds)
            }
            report.summarize()

            XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit", "visible highlight", "preview render"])
            XCTAssertEqual(report.budgets.map(\.budgetMilliseconds), [16, 50, 100])
            XCTAssertEqual(report.budgets.map(\.withinBudget), [false, false, milliseconds < 100])
            let result = try XCTUnwrap(report.budgets.last)
            XCTAssertEqual(result.p95Milliseconds, milliseconds)
            XCTAssertEqual(report.previewRender?.maximum, 400)
        }
    }

    func testPreviewRecognizesTheCommittedFixtureByContentAcrossRenames() {
        var report = makeReport(samples: 60)
        report.environment.previewWasVisible = true
        report.configuration.previewSampleCount = 1
        report.preview = [previewSample(index: 0, milliseconds: 110)]
        report.document.name = "copy.md"
        report.document.utf8Bytes = 91486
        report.document.sha256 = "abf647e3d51a8c7828aa9fcd6ea8078b55e2c3bfe332a797198712ef66df3297"
        report.summarize()
        XCTAssertEqual(report.budgets.last?.metric, "preview render")
        XCTAssertEqual(report.budgets.last?.withinBudget, false)

        report.document.sha256 = String(repeating: "0", count: 64)
        report.summarize()
        XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit", "visible highlight"])
    }

    func testMDXGetsNoPreviewBudgetBecauseASyntaxErrorAlsoCompletes() {
        let fixture = "abf647e3d51a8c7828aa9fcd6ea8078b55e2c3bfe332a797198712ef66df3297"
        for (bytes, digest) in [(100_000, String(repeating: "a", count: 64)), (91486, fixture)] {
            var report = makeReport(samples: 60)
            report.environment.previewWasVisible = true
            report.document.utf8Bytes = bytes
            report.document.sha256 = digest
            report.preview = (0 ..< 20).map { previewSample(index: $0, milliseconds: 5) }
            report.summarize()
            XCTAssertEqual(report.budgets.last?.metric, "preview render")

            report.document.fileKind = "mdx"
            report.summarize()
            XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit", "visible highlight"])
            XCTAssertEqual(report.previewRender?.count, 20)
        }
    }

    func testPreviewBudgetNeedsEveryConfiguredSample() {
        for (count, timeouts) in [(20, 0), (20, 1), (19, 1), (1, 3), (0, 3)] {
            var report = makeReport(samples: 60)
            report.environment.previewWasVisible = true
            report.preview = (0 ..< count).map { previewSample(index: $0, milliseconds: 80) }
            report.previewTimeouts = timeouts
            report.summarize()

            let preview = count == 20 && timeouts == 0 ? ["preview render"] : []
            XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit", "visible highlight"] + preview)
            XCTAssertTrue(report.budgets.allSatisfy(\.withinBudget))
            XCTAssertTrue(report.isAdmissible)
            XCTAssertEqual(report.previewRender?.count ?? 0, count)
            XCTAssertEqual(report.previewTimeouts, timeouts)
        }
    }

    func testPreviewIgnoresAReplacedCompletionFromAnOlderDocumentVersion() async throws {
        let host = try ProbeHost(text: String(repeating: "123456789\n", count: 10000))
        var render: (@MainActor (PreviewRenderTiming) -> Void)?
        var target = host.target()
        target.setRenderObserver = { render = $0 }
        target.previewIsVisible = { true }
        let probe = IOSPerformanceProbe()
        probe.target = { target }
        probe.configuration = .fast(samples: 0)
        probe.configuration.warmUpCount = 0
        probe.configuration.previewSampleCount = 1
        var renderedVersion: Int?
        host.onChange = {
            guard let render else { return }
            let currentVersion = host.documentVersion
            renderedVersion = currentVersion
            let now = CACurrentMediaTime()
            render(PreviewRenderTiming(
                renderID: 1,
                version: currentVersion - 1,
                sentUptime: now,
                completedUptime: now + 0.01
            ))
            render(PreviewRenderTiming(
                renderID: 2,
                version: currentVersion,
                sentUptime: now,
                completedUptime: now + 0.02
            ))
        }

        let report = try await probe.run()

        let expectedVersion = try XCTUnwrap(renderedVersion)
        XCTAssertEqual(report.preview.map(\.version), [expectedVersion])
        XCTAssertEqual(try XCTUnwrap(report.preview.first?.renderMilliseconds), 20, accuracy: 0.0001)
        XCTAssertTrue(report.documentRestored)
    }

    func testPreviewThatStopsRenderingGetsNoBudgetFromItsOneFastSample() async throws {
        let host = try ProbeHost(text: String(repeating: "123456789\n", count: 10000))
        var render: (@MainActor (PreviewRenderTiming) -> Void)?
        var target = host.target()
        target.setRenderObserver = { render = $0 }
        target.previewIsVisible = { true }
        let probe = IOSPerformanceProbe()
        probe.target = { target }
        probe.configuration = .fast(samples: 0)
        probe.configuration.warmUpCount = 0
        probe.configuration.previewSampleCount = 20
        probe.configuration.previewWaitMilliseconds = 500
        host.onChange = {
            guard let complete = render else { return }
            render = nil
            let now = CACurrentMediaTime()
            complete(PreviewRenderTiming(renderID: 1, version: 1, sentUptime: now, completedUptime: now + 0.08))
        }

        let report = try await probe.run()
        XCTAssertEqual(host.insertions, 4, "Three timeouts in a row end the phase")
        XCTAssertTrue(report.environment.previewWasVisible)
        XCTAssertEqual(report.previewRender?.count, 1)
        XCTAssertEqual(report.previewTimeouts, 3)
        XCTAssertFalse(report.budgets.contains { $0.metric == "preview render" })
        XCTAssertTrue(report.documentRestored)
    }

    func testHiddenOrWrongSizePreviewKeepsDiagnosticsAndOtherBudgets() throws {
        for (visible, bytes) in [(false, 100_000), (true, 1_048_962), (true, 100_001), (true, 42)] {
            var report = makeReport(samples: 60)
            report.environment.previewWasVisible = visible
            report.document.utf8Bytes = bytes
            let samples = [previewSample(index: 0, milliseconds: 80), previewSample(index: 1, milliseconds: 140)]
            report.preview = samples
            report.previewTimeouts = 1
            report.summarize()

            XCTAssertTrue(report.isAdmissible)
            XCTAssertEqual(report.budgets.map(\.metric), ["keystroke commit", "visible highlight"])
            XCTAssertEqual(report.budgets.map(\.withinBudget), [true, true])
            XCTAssertEqual(report.previewRender?.p95, 140)
            XCTAssertEqual(report.preview, samples)
            XCTAssertEqual(report.previewTimeouts, 1)
            let decoded = try JSONDecoder.iso8601.decode(IOSPerformanceReport.self, from: report.encodedJSON())
            XCTAssertEqual(decoded, report)
        }
    }

    func testLegacyReportPreservesRecordedVerdictUntilResummarized() throws {
        var legacy = makeReport(samples: 60)
        legacy.schema = 1
        legacy.preview = [previewSample(index: 0, milliseconds: 90)]
        legacy.summarize()
        legacy.budgets.append(IOSPerformanceBudgetResult(
            metric: "preview render", budgetMilliseconds: 100, p95Milliseconds: 90, withinBudget: true
        ))
        var decoded = try JSONDecoder.iso8601.decode(IOSPerformanceReport.self, from: legacy.encodedJSON())
        XCTAssertEqual(decoded, legacy)
        decoded.summarize()
        XCTAssertEqual(decoded.budgets.map(\.metric), ["keystroke commit", "visible highlight"])
        XCTAssertEqual(decoded.previewRender, legacy.previewRender)
    }

    func testHiddenRenderStaysDiagnosticWhenPreviewReturnsBeforeTheRunEnds() async throws {
        let host = try ProbeHost(text: String(repeating: "123456789\n", count: 10000))
        var render: (@MainActor (PreviewRenderTiming) -> Void)?
        var visible = true
        var target = host.target()
        target.setRenderObserver = { render = $0 }
        target.previewIsVisible = { visible }
        let probe = IOSPerformanceProbe()
        probe.target = { target }
        probe.configuration = .fast(samples: 0)
        probe.configuration.warmUpCount = 0
        probe.configuration.previewSampleCount = 2
        host.onChange = {
            guard let render else { return }
            let currentVersion = host.documentVersion
            visible = currentVersion != 1
            let now = CACurrentMediaTime()
            render(PreviewRenderTiming(
                renderID: currentVersion,
                version: currentVersion,
                sentUptime: now,
                completedUptime: now
            ))
            visible = true
        }

        let report = try await probe.run()
        XCTAssertTrue(visible)
        XCTAssertFalse(report.environment.previewWasVisible)
        XCTAssertEqual(report.document.utf8Bytes, 100_000)
        XCTAssertEqual(report.preview.map(\.version), [1, 2])
        XCTAssertEqual(report.previewRender?.count, 2)
        XCTAssertFalse(report.budgets.contains { $0.metric == "preview render" })
        XCTAssertTrue(report.documentRestored)
        XCTAssertNil(render)

        // Only the first completion was hidden. A new run on the same copy starts fresh.
        let control = try await probe.run()
        XCTAssertTrue(control.environment.previewWasVisible)
        XCTAssertEqual(control.previewRender?.count, 2)
        XCTAssertEqual(control.budgets.last?.metric, "preview render")
        XCTAssertEqual(control.budgets.last?.withinBudget, true)
        XCTAssertTrue(control.documentRestored)
        XCTAssertNil(render)
    }

    private func previewSample(index: Int, milliseconds: Double) -> IOSPerformancePreviewSample {
        IOSPerformancePreviewSample(
            index: index, version: index + 1, renderMilliseconds: milliseconds,
            editToCompleteMilliseconds: milliseconds + 150
        )
    }

    func testRunTypesMeasuresAndRestoresTheDocument() async throws {
        let host = try ProbeHost(text: "# Title\n\nbody 👨‍👩‍👧 text\nlast line\n")
        var highlight: (() -> Void)?
        var target = host.target()
        target.setHighlightObserver = { highlight = $0 }
        let probe = IOSPerformanceProbe()
        probe.target = { target }
        probe.configuration = .fast(samples: 5)
        host.onChange = { highlight?() }

        let report = try await probe.run()

        XCTAssertEqual(host.textView.text, host.original)
        XCTAssertTrue(report.documentRestored)
        XCTAssertEqual(report.typing.map(\.index), [0, 1, 2, 3, 4])
        XCTAssertEqual(host.insertions, 7, "Two warm-up keystrokes are typed and not reported")
        for sample in report.typing {
            XCTAssertGreaterThanOrEqual(sample.insertMilliseconds, 0)
            XCTAssertGreaterThanOrEqual(sample.commitMilliseconds, sample.insertMilliseconds)
            XCTAssertGreaterThanOrEqual(sample.refreshMilliseconds, sample.commitMilliseconds)
            XCTAssertNotNil(sample.highlightMilliseconds)
        }
        XCTAssertEqual(report.document.utf16Length, (host.original as NSString).length)
        XCTAssertEqual(report.document.sha256.count, 64)
        XCTAssertNil(highlight, "The run removes its observers")
        XCTAssertEqual(report.preview, [])
        XCTAssertTrue(report.inadmissibleReasons.contains { $0.contains("Only 5 keystroke samples") })
    }

    func testRefusedKeystrokeStopsTheRunAndLeavesTheTextAlone() async throws {
        let host = try ProbeHost(text: "alpha\nbeta\n")
        host.refusesAfter = 3
        let probe = IOSPerformanceProbe()
        probe.target = { host.target() }
        probe.configuration = .fast(samples: 5)
        do {
            _ = try await probe.run()
            XCTFail("A refused keystroke must stop the run")
        } catch {
            XCTAssertEqual(error as? IOSPerformanceProbeFailure, .keystrokeRefused)
        }
        XCTAssertEqual(host.textView.text, host.original)
    }

    func testReadOnlyAndMissingDocumentsAreRefusedBeforeTyping() async throws {
        let host = try ProbeHost(text: "alpha")
        let probe = IOSPerformanceProbe()
        probe.target = { host.target(canWrite: false) }
        await assertFailure(probe, .readOnly)
        probe.target = { nil }
        await assertFailure(probe, .noDocument)
        XCTAssertEqual(host.insertions, 0)
        XCTAssertEqual(host.textView.text, "alpha")
    }

    func testReportFileIsWrittenAsJSON() throws {
        var report = makeReport(samples: 60)
        report.summarize()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try XCTUnwrap(IOSPerformanceReportFile(report: report, directory: directory))
        XCTAssertEqual(file.url.lastPathComponent, "plainsong-ios-perf-20261115-000000.json")
        let decoded = try JSONDecoder.iso8601.decode(IOSPerformanceReport.self, from: Data(contentsOf: file.url))
        XCTAssertEqual(decoded, report)
    }

    private func assertFailure(
        _ probe: IOSPerformanceProbe,
        _ expected: IOSPerformanceProbeFailure,
        line: UInt = #line
    ) async {
        do {
            _ = try await probe.run()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? IOSPerformanceProbeFailure, expected, line: line)
        }
    }

    private func makeReport(samples: Int, commit: Double = 4, highlight: Double? = 30) -> IOSPerformanceReport {
        IOSPerformanceReport(
            environment: IOSPerformanceEnvironment(
                deviceModel: "iPhone15,2",
                systemVersion: "27.0",
                appVersion: "1.0",
                appBuild: "1",
                buildConfiguration: "Release",
                maximumFramesPerSecond: 120,
                frameIntervalMilliseconds: 8.3,
                thermalStateAtStart: "nominal",
                thermalStateAtEnd: "fair",
                lowPowerMode: false,
                editorWasFirstResponder: true,
                previewWasVisible: false,
                startedAt: Date(timeIntervalSince1970: 1_794_700_800)
            ),
            document: IOSPerformanceDocument(
                name: "perf-100kb.md",
                fileKind: "markdown",
                utf8Bytes: 100_000,
                utf16Length: 99000,
                sha256: String(repeating: "a", count: 64),
                caretUTF16Offset: 49000
            ),
            configuration: IOSPerformanceProbeConfiguration(),
            typing: (0 ..< samples).map {
                IOSPerformanceTypingSample(
                    index: $0,
                    insertMilliseconds: 1,
                    commitMilliseconds: commit,
                    refreshMilliseconds: commit + 4,
                    highlightMilliseconds: highlight
                )
            },
            preview: [],
            previewTimeouts: 0,
            documentRestored: true,
            highlightMissing: 0,
            budgets: [],
            inadmissibleReasons: []
        )
    }
}

private extension IOSPerformanceProbeConfiguration {
    static func fast(samples: Int) -> IOSPerformanceProbeConfiguration {
        var configuration = IOSPerformanceProbeConfiguration()
        configuration.warmUpCount = 2
        configuration.sampleCount = samples
        configuration.keystrokeIntervalMilliseconds = 10
        configuration.highlightWaitMilliseconds = 40
        configuration.previewSampleCount = 0
        return configuration
    }
}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// A text view in a real window, so layout, the run loop commit and the display link run.
/// UIKit does not ask the delegate about a programmatic `insertText`, so the counting and
/// the refusal sit in an override, where the production text view has its own check.
@MainActor
private final class ProbeHost: NSObject, UITextViewDelegate {
    final class TextView: UITextView {
        var refusesAfter: Int?
        private(set) var insertions = 0

        override func insertText(_ text: String) {
            if let refusesAfter, insertions >= refusesAfter {
                return
            }
            insertions += 1
            super.insertText(text)
        }
    }

    let textView = TextView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let window: UIWindow
    let original: String
    var onChange: (() -> Void)?
    private(set) var documentVersion = 0

    var insertions: Int {
        textView.insertions
    }

    var refusesAfter: Int? {
        get { textView.refusesAfter }
        set { textView.refusesAfter = newValue }
    }

    init(text: String) throws {
        window = try makeHostedTestWindow(width: 320, height: 480)
        original = text
        super.init()
        textView.text = text
        textView.delegate = self
        let controller = UIViewController()
        controller.view.addSubview(textView)
        window.rootViewController = controller
        window.isHidden = false
    }

    func target(canWrite: Bool = true) -> IOSPerformanceProbeTarget {
        IOSPerformanceProbeTarget(
            textView: textView,
            documentName: "probe.md",
            fileKind: "markdown",
            canWrite: canWrite,
            documentVersion: { [weak self] in self?.documentVersion }
        )
    }

    func textViewDidChange(_: UITextView) {
        documentVersion += 1
        onChange?()
    }
}
