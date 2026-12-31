import CryptoKit
import Foundation
import PreviewKit
import QuartzCore
import SwiftUI
import UIKit

struct IOSPerformanceProbeConfiguration: Codable, Equatable {
    enum Caret: String, Codable, CaseIterable { case start, middle, end }
    static let minimumAcceptedSamples = 60
    var caret: Caret = .middle, warmUpCount = 10, sampleCount = minimumAcceptedSamples
    var keystrokeIntervalMilliseconds = 150, highlightWaitMilliseconds = 500
    var previewSampleCount = 20, previewWaitMilliseconds = 5000
}

struct IOSPerformanceTypingSample: Codable, Equatable {
    let index: Int, insertMilliseconds: Double, commitMilliseconds: Double, refreshMilliseconds: Double
    let highlightMilliseconds: Double?
}

struct IOSPerformancePreviewSample: Codable, Equatable {
    let index: Int, version: Int, renderMilliseconds: Double, editToCompleteMilliseconds: Double
}

struct IOSPerformanceSummary: Codable, Equatable {
    let count: Int, median: Double, p95: Double, maximum: Double
    static func of(_ vals: [Double]) -> Self? {
        guard !vals.isEmpty else { return nil }; let srt = vals.sorted()
        let rk: (Double) -> Double = { srt[min(max(Int(($0 * Double(srt.count)).rounded(.up)), 1), srt.count) - 1] }
        return .init(count: srt.count, median: rk(0.5), p95: rk(0.95), maximum: srt.last ?? 0)
    }
}

struct IOSPerformanceEnvironment: Codable, Equatable {
    var deviceModel: String, systemVersion: String, appVersion: String, appBuild: String, buildConfiguration: String
    var maximumFramesPerSecond: Int, frameIntervalMilliseconds: Double?, thermalStateAtStart: String
    var thermalStateAtEnd: String, lowPowerMode: Bool, editorWasFirstResponder: Bool, previewWasVisible: Bool
    var startedAt: Date
}

struct IOSPerformanceDocument: Codable, Equatable {
    var name: String, fileKind: String, utf8Bytes: Int, utf16Length: Int, sha256: String, caretUTF16Offset: Int
}

struct IOSPerformanceBudgetResult: Codable, Equatable {
    let metric: String, budgetMilliseconds: Double, p95Milliseconds: Double, withinBudget: Bool
}

struct IOSPerformanceReport: Codable, Equatable {
    static let currentSchema = 1
    var schema = currentSchema; var environment: IOSPerformanceEnvironment, document: IOSPerformanceDocument
    var configuration: IOSPerformanceProbeConfiguration, typing: [IOSPerformanceTypingSample]
    var preview: [IOSPerformancePreviewSample], previewTimeouts: Int, documentRestored: Bool
    var insert: IOSPerformanceSummary?, commit: IOSPerformanceSummary?, refresh: IOSPerformanceSummary?
    var highlight: IOSPerformanceSummary?; var highlightMissing: Int; var previewRender: IOSPerformanceSummary?
    var budgets: [IOSPerformanceBudgetResult], inadmissibleReasons: [String]
    var isAdmissible: Bool {
        inadmissibleReasons.isEmpty
    }

    mutating func summarize() {
        insert = .of(typing.map(\.insertMilliseconds)); commit = .of(typing.map(\.commitMilliseconds))
        refresh = .of(typing.map(\.refreshMilliseconds)); let highs = typing.compactMap(\.highlightMilliseconds)
        highlight = .of(highs); highlightMissing = typing.count - highs.count
        previewRender = .of(preview.map(\.renderMilliseconds))
        budgets = [("keystroke commit", 16.0, commit), ("visible highlight", 50.0, highlight),
                   ("preview render", 100.0, previewRender)].compactMap { nm, lim, sm in
            sm.map { .init(metric: nm, budgetMilliseconds: lim, p95Milliseconds: $0.p95, withinBudget: $0.p95 < lim) }
        }
        let env = environment, cfg = env.buildConfiguration,
            minS = IOSPerformanceProbeConfiguration.minimumAcceptedSamples
        let hot = [env.thermalStateAtStart, env.thermalStateAtEnd].first { $0 == "serious" || $0 == "critical" }
        inadmissibleReasons = [
            cfg != "Release" ? "Build configuration is \(cfg), not Release." : nil,
            env.lowPowerMode ? "Low Power Mode was on." : nil, hot.map { "Thermal state was \($0)." },
            typing.count < minS ? "Only \(typing.count) keystroke samples; \(minS) are required." : nil,
            !documentRestored ? "The document was not restored to its starting text." : nil,
        ].compactMap(\.self)
    }

    func encodedJSON() throws -> Data {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601; return try enc.encode(self)
    }
}

struct IOSPerformanceReportFile {
    let url: URL
    init?(report: IOSPerformanceReport, directory: URL = FileManager.default.temporaryDirectory) {
        let fmt = DateFormatter(); fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC"); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let dst = directory
            .appendingPathComponent("plainsong-ios-perf-\(fmt.string(from: report.environment.startedAt)).json")
        guard let data = try? report.encodedJSON(),
              (try? data.write(to: dst, options: .atomic)) != nil else { return nil }
        url = dst
    }
}

@MainActor final class IOSPerformanceFrameClock: NSObject {
    private typealias Cont = CheckedContinuation<CFTimeInterval, Never>
    private struct Commit { let id: UUID, obs: CFRunLoopObserver, cont: Cont }
    private let screen: UIScreen?; private var link: CADisplayLink?
    private var refreshWaiters: [(CFTimeInterval, Cont)] = [], commitWaiters: [Commit] = []
    private(set) var lastFrameInterval: CFTimeInterval?; let maximumFramesPerSecond: Int
    init(screen: UIScreen?) {
        self.screen = screen; maximumFramesPerSecond = screen?.maximumFramesPerSecond ?? 60
    }

    func start() {
        guard link == nil else { return }; let sel = #selector(tick(_:)), fps = Float(maximumFramesPerSecond)
        let dl = screen?.displayLink(withTarget: self, selector: sel) ?? CADisplayLink(target: self, selector: sel)
        dl.preferredFrameRateRange = .init(minimum: min(60, fps), maximum: fps, preferred: fps)
        dl.add(to: .main, forMode: .common); link = dl
    }

    func stop() {
        link?.invalidate(); link = nil; let now = CACurrentMediaTime(), main = CFRunLoopGetMain()
        commitWaiters.forEach { CFRunLoopRemoveObserver(main, $0.obs, .commonModes); $0.cont.resume(returning: now) }
        commitWaiters = []; refreshWaiters.forEach { $0.1.resume(returning: now) }; refreshWaiters = []
    }

    func afterCommit() async -> CFTimeInterval {
        let id = UUID(), act = CFRunLoopActivity.beforeWaiting.rawValue
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let cb: (CFRunLoopObserver?, CFRunLoopActivity) -> Void = { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.resolveCommit(id, time: CACurrentMediaTime()) }
                }
                guard !Task.isCancelled,
                      let obs = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, act, false, .max, cb)
                else { cont.resume(returning: CACurrentMediaTime()); return }
                commitWaiters.append(.init(id: id, obs: obs, cont: cont))
                CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            }
        } onCancel: { Task { @MainActor [weak self] in self?.resolveCommit(id, time: CACurrentMediaTime()) } }
    }

    func refresh(atOrAfter time: CFTimeInterval) async -> CFTimeInterval {
        guard link != nil else { return CACurrentMediaTime() }
        return await withCheckedContinuation { refreshWaiters.append((time, $0)) }
    }

    private func resolveCommit(_ id: UUID, time: CFTimeInterval) {
        guard let idx = commitWaiters.firstIndex(where: { $0.id == id }) else { return }
        let cm = commitWaiters.remove(at: idx)
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), cm.obs, .commonModes); cm.cont.resume(returning: time)
    }

    @objc private func tick(_ link: CADisplayLink) {
        lastFrameInterval = link.targetTimestamp - link.timestamp; guard !refreshWaiters.isEmpty else { return }
        refreshWaiters = refreshWaiters.filter { after, cont in
            if link.timestamp >= after { cont.resume(returning: link.timestamp); return false }; return true
        }
    }
}

@MainActor struct IOSPerformanceProbeTarget {
    let textView: UITextView, documentName: String, fileKind: String, canWrite: Bool
    var setHighlightObserver: ((() -> Void)?) -> Void = { _ in }
    var setRenderObserver: ((@MainActor (PreviewRenderTiming) -> Void)?) -> Void = { _ in }
    var previewIsVisible: () -> Bool = { false }
}

enum IOSPerformanceProbeFailure: Int, Error, Equatable, CustomStringConvertible {
    case noDocument, readOnly, composing, keystrokeRefused
    var description: String {
        ["Open a document first.", "This document is read-only.", "Finish the current text composition first.",
         "The editor did not accept a keystroke, so the run stopped."][rawValue]
    }
}

@MainActor final class IOSPerformanceProbe: ObservableObject {
    enum Phase: Equatable { case idle, running(String), finished(IOSPerformanceReport), failed(String) }
    @Published var isPanelPresented = false
    @Published var configuration = IOSPerformanceProbeConfiguration()
    @Published private(set) var phase: Phase = .idle
    var target: () -> IOSPerformanceProbeTarget? = { nil }; private var task: Task<Void, Never>?
    private var hiTime: CFTimeInterval?, renders: [PreviewRenderTiming] = [], inserted = 0
    var isRunning: Bool {
        if case .running = phase { true } else { false }
    }

    func cancel() {
        task?.cancel()
    }

    func reset() {
        if !isRunning { phase = .idle }
    }

    func start() {
        guard !isRunning else { return }
        task = Task { [weak self] in
            guard let self else { return }
            do { phase = try await .finished(run()) } catch let fail as IOSPerformanceProbeFailure {
                phase = .failed(fail.description)
            } catch { phase = .failed("The run was cancelled.") }
        }
    }

    func run() async throws -> IOSPerformanceReport {
        guard let tgt = target() else { throw IOSPerformanceProbeFailure.noDocument }
        guard tgt.canWrite else { throw IOSPerformanceProbeFailure.readOnly }
        let tv = tgt.textView; guard tv.markedTextRange == nil else { throw IOSPerformanceProbeFailure.composing }
        let orig = tv.text ?? "", off = Self.caretOffset(configuration.caret, in: orig), wasFR = tv.isFirstResponder
        if !wasFR { tv.becomeFirstResponder() }; tv.selectedRange = NSRange(location: off, length: 0)
        tv.scrollRangeToVisible(tv.selectedRange)
        let clk = IOSPerformanceFrameClock(screen: tv.window?.windowScene?.screen)
        clk.start(); hiTime = nil; renders = []; inserted = 0
        tgt.setHighlightObserver { [weak self] in self?.hiTime = CACurrentMediaTime() }
        tgt.setRenderObserver { [weak self] in self?.renders.append($0) }
        let thermal = ProcessInfo.processInfo.thermalState, startedAt = Date()
        defer { tgt.setHighlightObserver(nil); tgt.setRenderObserver(nil); clk.stop() }
        var typing: [IOSPerformanceTypingSample] = [], prev: [IOSPerformancePreviewSample] = [], timeouts = 0
        var failure: Error?
        do {
            try await Task.sleep(nanoseconds: 600_000_000); typing = try await measureTyping(tv, clock: clk)
            try await Task.sleep(nanoseconds: 600_000_000); (prev, timeouts) = try await measurePreview(tv)
        } catch { failure = error }
        if inserted > 0, tv.markedTextRange == nil {
            let typed = NSRange(location: off, length: inserted), src = (tv.text ?? "") as NSString
            if NSMaxRange(typed) <= src.length, src.substring(with: typed) == String(repeating: "x", count: inserted),
               let st = tv.position(from: tv.beginningOfDocument, offset: typed.location),
               let en = tv.position(from: st, offset: typed.length), let rng = tv.textRange(from: st, to: en)
            { tv.replace(rng, withText: ""); tv.selectedRange = NSRange(location: off, length: 0) }
        }
        let restored = (tv.text ?? "") == orig; inserted = 0; if let failure { throw failure }
        let sha = await Task.detached(priority: .utility) {
            SHA256.hash(data: Data(orig.utf8)).map { String(format: "%02x", $0) }.joined()
        }.value
        let env = Self.env(clk, thermal, wasFR, tgt.previewIsVisible(), startedAt)
        let doc = IOSPerformanceDocument(name: tgt.documentName, fileKind: tgt.fileKind, utf8Bytes: orig.utf8.count,
                                         utf16Length: orig.utf16.count, sha256: sha, caretUTF16Offset: off)
        var rep = IOSPerformanceReport(environment: env, document: doc, configuration: configuration, typing: typing,
                                       preview: prev, previewTimeouts: timeouts, documentRestored: restored,
                                       highlightMissing: 0, budgets: [], inadmissibleReasons: [])
        rep.summarize(); return rep
    }

    private func typeOne(_ tv: UITextView) throws -> (CFTimeInterval, CFTimeInterval) {
        guard tv.markedTextRange == nil else { throw IOSPerformanceProbeFailure.composing }
        let len = tv.textStorage.length, st = CACurrentMediaTime(); tv.insertText("x"); let ret = CACurrentMediaTime()
        guard tv.textStorage.length == len + 1 else { throw IOSPerformanceProbeFailure.keystrokeRefused }
        inserted += 1; return (st, ret)
    }

    private func measureTyping(_ tv: UITextView, clock: IOSPerformanceFrameClock) async throws
        -> [IOSPerformanceTypingSample]
    {
        let cfg = configuration, total = cfg.warmUpCount + cfg.sampleCount
        let iv = Double(cfg.keystrokeIntervalMilliseconds) / 1000, hi = Double(cfg.highlightWaitMilliseconds) / 1000
        var out: [IOSPerformanceTypingSample] = []
        for idx in 0 ..< total {
            try Task.checkCancellation(); if idx % 10 == 0 { phase = .running("Typing \(idx) of \(total)") }
            hiTime = nil; let (st, ret) = try typeOne(tv)
            let com = await clock.afterCommit(), ref = await clock.refresh(atOrAfter: com)
            while hiTime == nil, CACurrentMediaTime() - st < hi {
                try await Task.sleep(nanoseconds: 4_000_000)
            }
            if idx >= cfg.warmUpCount {
                out.append(.init(index: idx - cfg.warmUpCount, insertMilliseconds: (ret - st) * 1000,
                                 commitMilliseconds: (com - st) * 1000, refreshMilliseconds: (ref - st) * 1000,
                                 highlightMilliseconds: hiTime.map { ($0 - st) * 1000 }))
            }
            let rem = iv - (CACurrentMediaTime() - st)
            if rem > 0 { try await Task.sleep(nanoseconds: UInt64(rem * 1_000_000_000)) }
        }
        return out
    }

    private func measurePreview(_ tv: UITextView) async throws -> ([IOSPerformancePreviewSample], Int) {
        let cfg = configuration, wait = Double(cfg.previewWaitMilliseconds) / 1000
        var out: [IOSPerformancePreviewSample] = [], timeouts = 0, consec = 0
        for idx in 0 ..< cfg.previewSampleCount where consec < 3 {
            try Task.checkCancellation(); phase = .running("Preview \(idx) of \(cfg.previewSampleCount)")
            renders.removeAll(); let (st, _) = try typeOne(tv); var tm: PreviewRenderTiming?
            while tm == nil, CACurrentMediaTime() - st < wait {
                try await Task.sleep(nanoseconds: 10_000_000); tm = renders.first { $0.sentUptime >= st }
            }
            guard let tm else { timeouts += 1; consec += 1; continue }; consec = 0
            out.append(.init(index: idx, version: tm.version, renderMilliseconds: tm.duration * 1000,
                             editToCompleteMilliseconds: (tm.completedUptime - st) * 1000))
        }
        return (out, timeouts)
    }

    static func caretOffset(_ caret: IOSPerformanceProbeConfiguration.Caret, in text: String) -> Int {
        let src = text as NSString
        return caret == .start ? 0 : (caret == .end ? src.length
            : (src.length > 0 ? src.lineRange(for: .init(location: src.length / 2, length: 0)).location : 0))
    }

    private static func env(_ clk: IOSPerformanceFrameClock, _ th: ProcessInfo.ThermalState,
                            _ wasFR: Bool, _ prev: Bool, _ at: Date) -> IOSPerformanceEnvironment
    {
        let info = Bundle.main.infoDictionary ?? [:], proc = ProcessInfo.processInfo
        let nm = ["nominal", "fair", "serious", "critical"]
        let sName = { (rv: Int) in (0 ..< nm.count).contains(rv) ? nm[rv] : "unknown" }
        #if DEBUG
            let cfg = "Debug"
        #else
            let cfg = "Release"
        #endif
        var sys = utsname(); uname(&sys)
        let mdl = withUnsafeBytes(of: &sys.machine) {
            String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) ?? "unknown"
        }
        return .init(deviceModel: mdl, systemVersion: UIDevice.current.systemVersion,
                     appVersion: info["CFBundleShortVersionString"] as? String ?? "",
                     appBuild: info["CFBundleVersion"] as? String ?? "", buildConfiguration: cfg,
                     maximumFramesPerSecond: clk.maximumFramesPerSecond,
                     frameIntervalMilliseconds: clk.lastFrameInterval.map { $0 * 1000 },
                     thermalStateAtStart: sName(th.rawValue), thermalStateAtEnd: sName(proc.thermalState.rawValue),
                     lowPowerMode: proc.isLowPowerModeEnabled, editorWasFirstResponder: wasFR,
                     previewWasVisible: prev, startedAt: at)
    }
}

struct IOSPerformanceProbePanel: View {
    @ObservedObject var probe: IOSPerformanceProbe
    @State private var reportFile: IOSPerformanceReportFile?

    var body: some View {
        let pr = probe
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Performance Probe").font(.headline); Spacer()
                Button("Close") { pr.cancel(); pr.isPanelPresented = false; pr.reset() }.disabled(pr.isRunning)
            }
            switch pr.phase {
            case .idle:
                Text("Types into the open document, measures each keystroke, then deletes what it typed. " +
                    "Use a disposable copy of a test file.").iosMuted(.footnote)
                Picker("Caret", selection: $probe.configuration.caret) {
                    ForEach(IOSPerformanceProbeConfiguration.Caret.allCases, id: \.self) {
                        Text($0.rawValue.capitalized).tag($0)
                    }
                }.pickerStyle(.segmented); Button("Start", action: pr.start).buttonStyle(.borderedProminent)
            case let .running(prog):
                HStack { ProgressView(); Text(prog).font(.footnote).monospacedDigit(); Spacer(); Button(
                    "Cancel",
                    action: pr.cancel
                ) }
            case let .failed(msg): Text(msg).font(.footnote); Button("Try Again", action: pr.reset)
            case let .finished(rep):
                let rows = [("Insert", rep.insert), ("Commit", rep.commit), ("Refresh", rep.refresh),
                            ("Highlight", rep.highlight), ("Preview render", rep.previewRender)]
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(rows, id: \.0) { title, sum in
                        HStack {
                            Text(title); Spacer()
                            if let st = sum {
                                Text(String(format: "p50 %.1f  p95 %.1f  max %.1f ms  (n=%d)",
                                            st.median, st.p95, st.maximum, st.count))
                            } else { Text("no samples").foregroundStyle(.secondary) }
                        }
                    }
                    if rep
                        .highlightMissing >
                        0 { Text("\(rep.highlightMissing) keystrokes had no highlight inside the wait.") }
                    if rep.previewTimeouts > 0 { Text("\(rep.previewTimeouts) preview renders timed out.") }
                    ForEach(rep.inadmissibleReasons, id: \.self) { Label($0, systemImage: "exclamationmark.triangle") }
                }.font(.footnote).monospacedDigit()
                HStack {
                    if let file = reportFile { ShareLink(item: file.url) { Label(
                        "Share Report",
                        systemImage: "square.and.arrow.up"
                    ) } }
                    Spacer(); Button("Run Again", action: pr.reset)
                }
                .task(id: rep) {
                    reportFile = await Task.detached(priority: .utility) { IOSPerformanceReportFile(report: rep) }
                        .value
                }
            }
        }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 12)
            .iosID("performanceProbe")
    }
}

extension EnvironmentValues { @Entry var plainsongPerformanceProbe: IOSPerformanceProbe? }
