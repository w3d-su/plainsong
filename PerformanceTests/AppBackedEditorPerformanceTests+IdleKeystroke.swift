import AppKit
import Darwin
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
import SwiftUI
import XCTest

/// Why the first keystroke after an idle pause is slower than the next ones
/// (`docs/perf/2026-11-18-keystroke-native-copy.md`,
/// `docs/perf/2026-11-28-idle-first-keystroke.md`). Each trial waits an idle time, then
/// types `…_KEYSTROKES` keystrokes 80 ms apart, and records for every keystroke the hosted
/// §12 measure, the main thread's CPU time, its retired instructions and cycles on each
/// core type, its user and system time, and the process's page faults. Options and their
/// validation are in `IdleKeystrokeOptions`. With the defaults (arm `none`, no diagnostic
/// flag) only allocation-free counter reads run between the idle and the first keystroke.
/// `…_MEMORY=1` or any other arm adds, in every trial, two `task_info` calls before the
/// first keystroke and a malloc-totals read after each keystroke; `…_REGIONS=1` and
/// `…_HEAP=1` walk the VM regions right before the first keystroke, so their
/// first-keystroke timing is not the editor's.
@MainActor
extension AppBackedEditorPerformanceTests {
    struct IdleKeystrokeSample: Codable {
        let trial: Int
        let idleMilliseconds: Double
        let position: Int
        let handlerMilliseconds: Double
        let cpuMilliseconds: Double
        let instructions: UInt64
        let cycles: UInt64
        /// Per performance level, level 0 being the performance cores.
        let levels: [ThreadCounters.Level]
        let faults: Int
        let pageins: Int
        let startCPU: Int
        let endCPU: Int
        let qualityOfService: UInt32
        /// The trial's arm (`IdleKeystrokeArm`) and, on its first keystroke, the faults the
        /// arm's touch took after the idle.
        let arm: String
        let armFaults: Int
        /// The `keepWarm` or `regionWalk` walks of the idle, on the first keystroke.
        let walk: IdleProbeHeapWarmer.Counts?
        /// Faults from the counter read just before the measure to the end of `insertText`,
        /// and the time `insertText` took, before the SwiftUI settle.
        let insertFaults: Int
        let insertMilliseconds: Double
        /// Memory before the idle, after it (before a touch arm), and around this keystroke.
        /// `memoryAfterIdle` and `memoryBefore` are kernel-only (`TaskMemorySnapshot`).
        let memoryBeforeIdle: TaskMemorySnapshot?
        let memoryAfterIdle: TaskMemorySnapshot?
        let memoryBefore: TaskMemorySnapshot?
        let memoryAfter: TaskMemorySnapshot?
        /// Pages per VM region tag before and after a trial's first keystroke.
        let regionsBefore: [String: VMRegionCensus.Pages]?
        let regionsAfter: [String: VMRegionCensus.Pages]?
        /// Trimmer events (start, trim, trimmed, complete, …) since the previous keystroke.
        let trimmerEvents: [String]
    }

    func testFirstKeystrokeAfterAnIdlePause() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["PLAINSONG_RUN_IDLE_KEYSTROKE_PROBE"] == "1" else {
            throw XCTSkip("opt-in probe: TEST_RUNNER_PLAINSONG_RUN_IDLE_KEYSTROKE_PROBE=1")
        }
        let counters = try XCTUnwrap(ThreadCounters(), "thread_selfcounts kinds 1 and 4 are unavailable")
        let options = try IdleKeystrokeOptions(environment: environment)
        let fixture = options.fixture
        let source = try Self.fixtureText("Fixtures/\(fixture)")
        print("IDLE KEYSTROKE fixture \(fixture): \(source.utf8.count) UTF-8 bytes, \(source.utf16.count) UTF-16 units")
        print("IDLE KEYSTROKE options idles \(options.idles) keystrokes \(options.keystrokes) "
            + "repetitions \(options.repetitions) arms \(options.arms.map(\.rawValue)) "
            + "heap \(options.heapAttribution) regions \(options.regionCensus) memory \(options.recordsMemory) "
            + "load \(Self.idleProbeLoad())")
        if options.perturbsFirstKeystroke {
            print("IDLE KEYSTROKE diagnostic run: a VM region walk precedes each first keystroke; "
                + "its timing and core placement are not the editor's")
        }
        let app = try await makeAppFixture(
            source: source,
            directoryPrefix: "IdleKeystroke",
            fileName: "large.md"
        )
        defer { tearDownAppFixture(app) }
        XCTAssertTrue(app.editor.window.makeFirstResponder(app.editor.textView))
        app.editor.textView.textSelection = NSRange(location: 0, length: 0)
        print("IDLE KEYSTROKE host active \(NSApp.isActive), main thread QoS \(qos_class_self().rawValue)")
        var trimmerEvents: [String] = []
        app.editor.coordinator.textElementCacheTrimmer.probeHandler = { event, _ in trimmerEvents.append(event) }
        defer { app.editor.coordinator.textElementCacheTrimmer.probeHandler = nil }

        // Warm up: a burst, so the first trial does not also pay first-use costs.
        for _ in 0 ..< 10 {
            _ = await measureHostedUpdate(in: app.editor) {
                app.editor.textView.insertText("a", replacementRange: .notFound)
            }
            cancelScheduledAppWork(in: app.appState)
            try await Task.sleep(for: .milliseconds(80))
        }

        // Profile mode: type continuously so an external `sample` sees mostly keystroke work.
        if let seconds = options.profileSeconds {
            print("IDLE KEYSTROKE profile start")
            let end = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < end {
                _ = await measureHostedUpdate(in: app.editor) {
                    app.editor.textView.insertText("a", replacementRange: .notFound)
                }
                cancelScheduledAppWork(in: app.appState)
                try await Task.sleep(for: .milliseconds(20))
            }
            print("IDLE KEYSTROKE profile end")
            return
        }

        var generator = IdleProbeRandom(seed: 20_261_118)
        var samples: [IdleKeystrokeSample] = []
        var trial = 0
        let heapAttribution = options.heapAttribution
        let regionCensus = options.regionCensus
        let recordMemory = options.recordsMemory
        let trials = options.idles.flatMap { idle in options.arms.map { (idle, $0) } }
        var levelWordsBefore = [UInt64](repeating: 0, count: counters.levelWordCount)
        var levelWordsAfter = [UInt64](repeating: 0, count: counters.levelWordCount)
        for repetition in 0 ..< options.repetitions {
            for (idle, arm) in trials.shuffled(using: &generator) {
                let memoryBeforeIdle = recordMemory ? TaskMemorySnapshot.read() : nil
                var walk = IdleProbeHeapWarmer.Counts()
                var decompressedPages: [UInt] = []
                if arm.walksDuringIdle {
                    // Walk every 500 ms, but end the last walk at least `quiet` before the
                    // first keystroke, so that keystroke never follows the walk's own CPU work
                    // (about 250 ms a walk) directly. The sample records the gap to the end of
                    // the idle, a lower bound on the gap to the keystroke.
                    let end = ContinuousClock.now + .milliseconds(idle)
                    let quiet = Duration.milliseconds(500)
                    var walkDuration = Duration.milliseconds(500)
                    var next = ContinuousClock.now + .milliseconds(500)
                    while next + walkDuration + quiet <= end {
                        try await Task.sleep(until: next)
                        let walkStart = ContinuousClock.now
                        walk.add(IdleProbeHeapWarmer.walk(read: arm == .keepWarm))
                        let walkEnd = ContinuousClock.now
                        walkDuration = walkEnd - walkStart
                        walk.milliseconds += Self.idleProbeMilliseconds(walkDuration)
                        next = walkEnd + .milliseconds(500)
                    }
                    walk.quietMilliseconds = Self.idleProbeMilliseconds(end - ContinuousClock.now)
                    try await Task.sleep(until: end)
                } else {
                    try await Task.sleep(for: .milliseconds(idle))
                }
                let memoryAfterIdle = recordMemory ? TaskMemorySnapshot.read(includingMalloc: false) : nil
                var armFaults = 0
                if arm != .none, !arm.walksDuringIdle {
                    let faultsBeforeTouch = TaskFaultCounters.read().faults
                    let touched = arm.touch(app)
                    armFaults = TaskFaultCounters.read().faults - faultsBeforeTouch
                    XCTAssertTrue(touched, "the \(arm.rawValue) arm read nothing")
                }
                for position in 0 ..< options.keystrokes {
                    if position > 0 { try await Task.sleep(for: .milliseconds(80)) }
                    let events = trimmerEvents
                    trimmerEvents = []
                    let memoryBefore = recordMemory ? TaskMemorySnapshot.read(includingMalloc: false) : nil
                    let regionsBefore = position == 0 && regionCensus ? VMRegionCensus.read() : nil
                    let compressedPages = position == 0 && heapAttribution ? CompressedPageAttribution.pagedOut() : []
                    var insertFaults = 0
                    var insertMilliseconds = 0.0
                    let faultsBefore = TaskFaultCounters.read()
                    let startCPU = IdleProbeProcessor.currentCPU()
                    let levelsReadBefore = counters.readLevels(into: &levelWordsBefore)
                    let before = counters.read()
                    let cpuBefore = Self.idleProbeThreadCPUMilliseconds()
                    let handler = await measureHostedUpdate(in: app.editor) {
                        let insertStart = DispatchTime.now().uptimeNanoseconds
                        app.editor.textView.insertText("a", replacementRange: .notFound)
                        insertMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - insertStart) / 1_000_000
                        insertFaults = TaskFaultCounters.read().faults - faultsBefore.faults
                    }
                    let cpu = Self.idleProbeThreadCPUMilliseconds() - cpuBefore
                    let after = counters.read()
                    let levelsReadAfter = counters.readLevels(into: &levelWordsAfter)
                    let endCPU = IdleProbeProcessor.currentCPU()
                    let faultsAfter = TaskFaultCounters.read()
                    // Before anything that could touch malloc's own pages (the malloc totals,
                    // the census), so the probe's reads are not counted as the keystroke's.
                    if !compressedPages.isEmpty {
                        decompressedPages = CompressedPageAttribution.residentPages(in: compressedPages)
                    }
                    let memoryAfter = recordMemory ? TaskMemorySnapshot.read() : nil
                    let regionsAfter = position == 0 && regionCensus ? VMRegionCensus.read() : nil
                    XCTAssertGreaterThanOrEqual(after.instructions, before.instructions, "a counter read failed")
                    XCTAssertTrue(levelsReadBefore && levelsReadAfter, "a per-level counter read failed")
                    cancelScheduledAppWork(in: app.appState)
                    samples.append(IdleKeystrokeSample(
                        trial: trial,
                        idleMilliseconds: idle,
                        position: position,
                        handlerMilliseconds: handler,
                        cpuMilliseconds: cpu,
                        instructions: after.instructions &- before.instructions,
                        cycles: after.cycles &- before.cycles,
                        levels: ThreadCounters.difference(
                            counters.levels(from: levelWordsAfter), counters.levels(from: levelWordsBefore)
                        ),
                        faults: faultsAfter.faults - faultsBefore.faults,
                        pageins: faultsAfter.pageins - faultsBefore.pageins,
                        startCPU: startCPU,
                        endCPU: endCPU,
                        qualityOfService: qos_class_self().rawValue,
                        arm: arm.rawValue,
                        armFaults: position == 0 ? armFaults : 0,
                        walk: position == 0 && arm.walksDuringIdle ? walk : nil,
                        insertFaults: insertFaults,
                        insertMilliseconds: insertMilliseconds,
                        memoryBeforeIdle: position == 0 ? memoryBeforeIdle : nil,
                        memoryAfterIdle: position == 0 ? memoryAfterIdle : nil,
                        memoryBefore: memoryBefore,
                        memoryAfter: memoryAfter,
                        regionsBefore: regionsBefore,
                        regionsAfter: regionsAfter,
                        trimmerEvents: events
                    ))
                }
                // A heap trial types one keystroke (`IdleKeystrokeOptions`), so the walk below
                // sees the blocks live right after the keystroke that decompressed the pages.
                if heapAttribution {
                    let owners = CompressedPageAttribution.attribute(pages: decompressedPages)
                    let total = owners.reduce(0) { $0 + $1.bytes }
                    print("IDLE KEYSTROKE HEAP trial \(trial) idle \(Int(idle)) ms arm \(arm.rawValue): "
                        + "\(decompressedPages.count) malloc pages decompressed, \(total / 1024) KiB attributed; "
                        + owners.prefix(12).map { "\($0.owner) \($0.bytes / 1024) KiB/\($0.blocks)" }
                        .joined(separator: ", "))
                }
                trial += 1
            }
            print("IDLE KEYSTROKE repetition \(repetition + 1)/\(options.repetitions) load \(Self.idleProbeLoad())")
        }
        reportIdleKeystrokes(samples, idles: options.idles)
    }

    func reportIdleKeystrokes(_ samples: [IdleKeystrokeSample], idles: [Double]) {
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return 0 }
            let middle = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        }
        let arms = IdleKeystrokeArm.allCases.map(\.rawValue).filter { arm in samples.contains { $0.arm == arm } }
        for idle in idles {
            for arm in arms {
                for first in [true, false] {
                    let rows = samples.filter {
                        $0.idleMilliseconds == idle && ($0.position == 0) == first && $0.arm == arm
                    }
                    guard !rows.isEmpty else { continue }
                    let placements = rows.compactMap { ThreadCounters.efficiencyMajority($0.levels) }
                    let performanceGigahertz = rows.compactMap(\.levels.first).map {
                        Double($0.cycles) / max($0.userMilliseconds + $0.systemMilliseconds, 0.001) / 1e6
                    }
                    print(String(
                        format: "IDLE KEYSTROKE idle %5.0f ms %@ %@: n=%d handler %.2f cpu %.2f ms, "
                            + "instructions %.2f M, cycles %.2f M (E %.2f M), P %.2f GHz, system %.2f ms, faults %.0f, "
                            + "E-majority %d/%d",
                        idle, arm, first ? "first " : "others", rows.count, median(rows.map(\.handlerMilliseconds)),
                        median(rows.map(\.cpuMilliseconds)), median(rows.map { Double($0.instructions) / 1e6 }),
                        median(rows.map { Double($0.cycles) / 1e6 }),
                        median(rows.map { Double($0.levels.dropFirst().reduce(0) { $0 + $1.cycles }) / 1e6 }),
                        median(performanceGigahertz),
                        median(rows.map { $0.levels.reduce(0) { $0 + $1.systemMilliseconds } }),
                        median(rows.map { Double($0.faults) }), placements.filter { $0 }.count, placements.count
                    ))
                }
            }
        }
        // Over the idle (before a touch arm): what the compressor took, and what a walk arm
        // added to the resident size. A walk that faulted in pages the process does not own
        // would show as resident growth without a matching footprint.
        for idle in idles {
            for arm in arms {
                let rows = samples.filter { $0.idleMilliseconds == idle && $0.position == 0 && $0.arm == arm }
                let deltas = rows.compactMap { row -> (resident: Double, footprint: Double, compressed: Double)? in
                    guard let before = row.memoryBeforeIdle, let after = row.memoryAfterIdle else { return nil }
                    return (
                        after.resident - before.resident, after.footprint - before.footprint,
                        after.compressed - before.compressed
                    )
                }
                guard !deltas.isEmpty else { continue }
                func range(_ values: [Double]) -> String {
                    String(
                        format: "%.1f (%.1f…%.1f)", median(values), values.min() ?? 0, values.max() ?? 0
                    )
                }
                var line = "IDLE KEYSTROKE memory idle \(Int(idle)) ms \(arm): n=\(deltas.count) MiB over the idle, "
                    + "resident \(range(deltas.map(\.resident))), footprint \(range(deltas.map(\.footprint))), "
                    + "compressed \(range(deltas.map(\.compressed)))"
                let walks = rows.compactMap(\.walk).filter { $0.walks > 0 }
                if !walks.isEmpty {
                    let perWalk = { (pages: Int, walk: IdleProbeHeapWarmer.Counts) in
                        Double(pages) / Double(walk.walks)
                    }
                    line += String(
                        format: "; per walk %.0f anonymous pages, %.0f other resident pages, %.0f ms; %d failed; "
                            + "quiet before the keystroke %.0f ms (min %.0f)",
                        median(walks.map { perWalk($0.anonymousPages, $0) }),
                        median(walks.map { perWalk($0.otherResidentPages, $0) }),
                        median(walks.map { $0.milliseconds / Double($0.walks) }),
                        walks.reduce(0) { $0 + $1.failedPages },
                        median(walks.compactMap(\.quietMilliseconds)), walks.compactMap(\.quietMilliseconds).min() ?? 0
                    )
                }
                print(line)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(samples) {
            print("IDLE KEYSTROKE JSON " + String(decoding: data, as: UTF8.self))
        }
    }
}

extension AppBackedEditorPerformanceTests {
    nonisolated static func idleProbeLoad() -> String {
        var load = [Double](repeating: 0, count: 3)
        return getloadavg(&load, 3) == 3 ? String(format: "%.2f %.2f %.2f", load[0], load[1], load[2]) : "unknown"
    }

    nonisolated static func idleProbeMilliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func idleProbeThreadCPUMilliseconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) * 1000 + Double(time.tv_nsec) / 1_000_000
    }
}

/// A seeded generator, so the trial order is reproducible.
struct IdleProbeRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
