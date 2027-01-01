import Foundation
import SwiftUI

/// What one probe run does. The defaults are the acceptance shape in
/// `docs/ios/handoffs/11-validation.md`: warm up, then at least 60 keystrokes at a fixed
/// place in the document.
struct IOSPerformanceProbeConfiguration: Codable, Equatable {
    enum Caret: String, Codable, CaseIterable, Identifiable {
        case start, middle, end
        var id: String {
            rawValue
        }

        var title: String {
            rawValue.capitalized
        }
    }

    static let minimumAcceptedSamples = 60
    var caret: Caret = .middle
    var warmUpCount = 10
    var sampleCount = IOSPerformanceProbeConfiguration.minimumAcceptedSamples
    /// Time from one keystroke to the next. A keystroke also waits for its highlight, up
    /// to `highlightWaitMilliseconds`, so a slow highlight stretches the interval.
    var keystrokeIntervalMilliseconds = 150
    var highlightWaitMilliseconds = 500
    var previewSampleCount = 20
    var previewWaitMilliseconds = 5000
}

/// One keystroke. Every time is milliseconds after the call that inserted the character.
struct IOSPerformanceTypingSample: Codable, Equatable {
    let index: Int
    let insertMilliseconds, commitMilliseconds, refreshMilliseconds: Double
    /// The visible-range highlight for this keystroke was painted. Nil when none was
    /// painted inside the wait.
    let highlightMilliseconds: Double?
}

/// One preview render, measured by PreviewKit from the hand-off to JavaScript to its
/// `renderComplete`. The 150 ms debounce before the hand-off is not part of it.
struct IOSPerformancePreviewSample: Codable, Equatable {
    let index, version: Int
    let renderMilliseconds, editToCompleteMilliseconds: Double
}

struct IOSPerformanceSummary: Codable, Equatable {
    let count: Int
    let median, p95, maximum: Double

    /// Nearest-rank percentiles, so every reported value is a sample that was measured.
    static func of(_ values: [Double]) -> IOSPerformanceSummary? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return IOSPerformanceSummary(
            count: sorted.count, median: nearestRank(0.5, in: sorted),
            p95: nearestRank(0.95, in: sorted), maximum: sorted[sorted.count - 1]
        )
    }

    static func nearestRank(_ fraction: Double, in sorted: [Double]) -> Double {
        let rank = Int((fraction * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

struct IOSPerformanceEnvironment: Codable, Equatable {
    var deviceModel, systemVersion, appVersion, appBuild, buildConfiguration: String
    var maximumFramesPerSecond: Int
    /// The display link's own interval while the run was measured.
    var frameIntervalMilliseconds: Double?
    var thermalStateAtStart, thermalStateAtEnd: String
    var lowPowerMode, editorWasFirstResponder, previewWasVisible: Bool
    var startedAt: Date
}

struct IOSPerformanceDocument: Codable, Equatable {
    var name, fileKind: String
    var utf8Bytes, utf16Length: Int
    var sha256: String
    var caretUTF16Offset: Int
}

/// Budgets from docs/release-performance.md. A comparison is reported only for a metric that has samples.
struct IOSPerformanceBudgetResult: Codable, Equatable {
    let metric: String
    let budgetMilliseconds, p95Milliseconds: Double
    let withinBudget: Bool
}

struct IOSPerformanceReport: Codable, Equatable {
    static let currentSchema = 1
    var schema = IOSPerformanceReport.currentSchema
    var environment: IOSPerformanceEnvironment
    var document: IOSPerformanceDocument
    var configuration: IOSPerformanceProbeConfiguration
    var typing: [IOSPerformanceTypingSample]
    var preview: [IOSPerformancePreviewSample]
    var previewTimeouts: Int
    /// The document's text equals the text the run started from.
    var documentRestored: Bool
    var insert, commit, refresh, highlight: IOSPerformanceSummary?
    var highlightMissing: Int
    var previewRender: IOSPerformanceSummary?
    var budgets: [IOSPerformanceBudgetResult]
    /// Empty when the run can be used as a measurement. Otherwise each entry says why not.
    var inadmissibleReasons: [String]

    var isAdmissible: Bool {
        inadmissibleReasons.isEmpty
    }

    mutating func summarize() {
        insert = .of(typing.map(\.insertMilliseconds))
        commit = .of(typing.map(\.commitMilliseconds))
        refresh = .of(typing.map(\.refreshMilliseconds))
        let highlights = typing.compactMap(\.highlightMilliseconds)
        highlight = .of(highlights)
        highlightMissing = typing.count - highlights.count
        previewRender = .of(preview.map(\.renderMilliseconds))
        budgets = [
            budget("keystroke commit", 16, commit),
            budget("visible highlight", 50, highlight),
            budget("preview render", 100, previewRender),
        ].compactMap { $0 }
        inadmissibleReasons = Self.reasons(for: self)
    }

    private func budget(_ metric: String, _ limit: Double,
                        _ summary: IOSPerformanceSummary?) -> IOSPerformanceBudgetResult?
    {
        summary.map {
            IOSPerformanceBudgetResult(
                metric: metric, budgetMilliseconds: limit, p95Milliseconds: $0.p95, withinBudget: $0.p95 < limit
            )
        }
    }

    static func reasons(for report: IOSPerformanceReport) -> [String] {
        var reasons: [String] = []
        let env = report.environment
        if env.buildConfiguration != "Release" {
            reasons.append("Build configuration is \(env.buildConfiguration), not Release.")
        }
        if env.lowPowerMode { reasons.append("Low Power Mode was on.") }
        if let hot = [env.thermalStateAtStart, env.thermalStateAtEnd]
            .first(where: { $0 == "serious" || $0 == "critical" })
        {
            reasons.append("Thermal state was \(hot).")
        }
        let minSamples = IOSPerformanceProbeConfiguration.minimumAcceptedSamples
        if report.typing.count < minSamples {
            reasons.append("Only \(report.typing.count) keystroke samples; \(minSamples) are required.")
        }
        if !report.documentRestored { reasons.append("The document was not restored to its starting text.") }
        return reasons
    }

    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// A compact card over the document. It stays small so the editor it measures remains on
/// screen, laid out and first responder.
struct IOSPerformanceProbePanel: View {
    @ObservedObject var probe: IOSPerformanceProbe

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Performance Probe").font(.headline)
                Spacer()
                Button("Close") {
                    probe.cancel()
                    probe.isPanelPresented = false
                    probe.reset()
                }
                .disabled(probe.isRunning)
            }
            content
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .accessibilityIdentifier("plainsong.ios.performanceProbe")
    }

    @ViewBuilder private var content: some View {
        switch probe.phase {
        case .idle:
            Text(
                "Types into the open document, measures each keystroke, then deletes what it typed. " +
                    "Use a disposable copy of a test file."
            )
            .font(.footnote).foregroundStyle(.secondary)
            Picker("Caret", selection: $probe.configuration.caret) {
                ForEach(IOSPerformanceProbeConfiguration.Caret.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Button("Start") { probe.start() }.buttonStyle(.borderedProminent)
        case let .running(progress):
            HStack {
                ProgressView()
                Text(progress).font(.footnote).monospacedDigit()
                Spacer()
                Button("Cancel") { probe.cancel() }
            }
        case let .failed(message):
            Text(message).font(.footnote)
            Button("Try Again") { probe.reset() }
        case let .finished(report):
            IOSPerformanceReportSummary(report: report)
            HStack {
                IOSPerformanceReportShareLink(report: report)
                Spacer()
                Button("Run Again") { probe.reset() }
            }
        }
    }
}

/// Writes the report file once per report. Building it in the panel's `body` rewrote the
/// JSON file on every redraw.
private struct IOSPerformanceReportShareLink: View {
    let report: IOSPerformanceReport
    @State private var file: IOSPerformanceReportFile?

    var body: some View {
        Group {
            if let file { ShareLink(item: file.url) { Label("Share Report", systemImage: "square.and.arrow.up") } }
        }
        .task(id: report) {
            file = await Task.detached(priority: .utility) { IOSPerformanceReportFile(report: report) }.value
        }
    }
}

private struct IOSPerformanceReportSummary: View {
    let report: IOSPerformanceReport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row("Insert", report.insert)
            row("Commit", report.commit)
            row("Refresh", report.refresh)
            row("Highlight", report.highlight)
            row("Preview render", report.previewRender)
            if report.highlightMissing > 0 {
                Text("\(report.highlightMissing) keystrokes had no highlight inside the wait.")
            }
            if report.previewTimeouts > 0 { Text("\(report.previewTimeouts) preview renders timed out.") }
            ForEach(report.inadmissibleReasons, id: \.self) { Label($0, systemImage: "exclamationmark.triangle") }
        }
        .font(.footnote).monospacedDigit()
    }

    private func row(_ title: String, _ summary: IOSPerformanceSummary?) -> some View {
        HStack {
            Text(title)
            Spacer()
            if let stats = summary {
                Text(String(
                    format: "p50 %.1f  p95 %.1f  max %.1f ms  (n=%d)",
                    stats.median, stats.p95, stats.maximum, stats.count
                ))
            } else {
                Text("no samples").foregroundStyle(.secondary)
            }
        }
    }
}

/// The report as a JSON file in the temporary directory, for the share sheet.
struct IOSPerformanceReportFile {
    let url: URL
    init?(report: IOSPerformanceReport, directory: URL = FileManager.default.temporaryDirectory) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory
            .appendingPathComponent("plainsong-ios-perf-\(formatter.string(from: report.environment.startedAt)).json")
        guard let data = try? report.encodedJSON(),
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        self.url = url
    }
}

private struct IOSPerformanceProbeKey: EnvironmentKey { static let defaultValue: IOSPerformanceProbe? = nil }
extension EnvironmentValues {
    var plainsongPerformanceProbe: IOSPerformanceProbe? {
        get { self[IOSPerformanceProbeKey.self] }
        set { self[IOSPerformanceProbeKey.self] = newValue }
    }
}
