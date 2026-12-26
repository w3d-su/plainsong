import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
import SwiftUI
import WorkspaceKit
import XCTest

/// Types into one of two mounted workspace windows on the same folder, with and without a
/// workspace search in either window. Copy into `PerformanceTests/` to run; see
/// `docs/perf/2026-12-27-shared-folder-search-typing.md`.
@MainActor
final class SharedFolderSearchTyping: XCTestCase {
    private enum Arm: String, CaseIterable {
        case none, own, other, otherHeavy, both

        /// `needle` is in 40 small files. `editor` is on 1,275 lines of the typed document too.
        var ownQuery: String? {
            switch self {
            case .own, .both: "needle"
            default: nil
            }
        }

        var otherQuery: String? {
            switch self {
            case .other, .both: "needle"
            case .otherHeavy: "editor"
            default: nil
            }
        }
    }

    private struct Mounted {
        let window: NSWindow
        let host: NSView
        let textView: MarkdownSTTextView
    }

    private struct Sample {
        var insert = 0.0
        var settled = 0.0
        var cpu = 0.0
    }

    private var windows: [NSWindow] = []

    func testTypingBesideASharedFolderSearch() async throws {
        let environment = ProcessInfo.processInfo.environment
        let rounds = Int(environment["PROBE_ROUNDS"] ?? "") ?? 6
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "SharedFolderSearchTyping-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppState(
            lastOpenedFileStore: NoStoredFiles(),
            recentItemStore: NoRecentItems(),
            shouldRestoreLastOpenedFile: false,
            userDefaults: defaults
        )
        let second = first.makeSiblingFacade(admitsFileOperations: true)
        first.preferences.setAutosaveIntervalSeconds(30)
        try await open(root, showing: "large.md", in: first)
        try await open(root, showing: "note-0.md", in: second)
        XCTAssertTrue(first.workspaceRootContext === second.workspaceRootContext)
        let typed = try await mount(first, originX: 0)
        _ = try await mount(second, originX: 960)
        defer { windows.forEach { $0.contentViewController = nil; $0.orderOut(nil) } }

        XCTAssertTrue(typed.window.makeFirstResponder(typed.textView))
        typed.textView.textSelection = NSRange(location: 0, length: 0)
        try await Task.sleep(for: .milliseconds(800))
        let source = first.shownSession.text
        var keys = 0
        var burst: [Arm: [Sample]] = [:]
        // Milliseconds from the last key to the next one. The refresh starts 500 ms after a key.
        let pauses = [505, 530, 570, 650]
        var afterPause: [Int: [Arm: [Sample]]] = [:]
        var stalls: [Arm: [(longest: Double, blocked: Double)]] = [:]
        var refreshes: [Arm: UInt64] = [:]

        func key(_ arm: Arm, record: Bool, into store: inout [Arm: [Sample]]) async {
            let sample = await measureKey(typed)
            keys += 1
            if record { store[arm, default: []].append(sample) }
        }

        for round in 0 ..< rounds + 1 {
            // Round 0 warms every path and is not recorded. Each later round starts one arm later.
            let order = Arm.allCases.indices.map { Arm.allCases[($0 + round) % Arm.allCases.count] }
            for arm in order {
                try await search(arm.ownQuery, in: first)
                try await search(arm.otherQuery, in: second)
                try await Task.sleep(for: .milliseconds(300))
                let before = second.workspaceSearchQueryGeneration
                for _ in 0 ..< 20 {
                    await key(arm, record: round > 0, into: &burst)
                    try await Task.sleep(for: .milliseconds(60))
                }
                XCTAssertEqual(second.workspaceSearchQueryGeneration, before, "no refresh inside a burst")
                for pause in pauses + pauses.reversed() {
                    try await Task.sleep(for: .milliseconds(pause))
                    await key(arm, record: round > 0, into: &afterPause[pause, default: [:]])
                }
                // No key follows this one, so only the refresh can hold the main thread.
                let stall = await mainThreadStall(for: .milliseconds(900))
                if round > 0 { stalls[arm, default: []].append(stall) }
                if round > 0 {
                    refreshes[arm, default: 0] += UInt64(second.workspaceSearchQueryGeneration - before)
                }
            }
        }

        // The keys reached the document, at the caret, through the app's own editor.
        XCTAssertEqual(first.shownSession.text.utf16.count, source.utf16.count + keys)
        XCTAssertTrue(first.shownSession.text.hasPrefix(String(repeating: "a", count: keys)))
        XCTAssertEqual(typed.textView.text, first.shownSession.text)

        // The call this change edits, alone: 2,000 edits with no pause between them.
        for arm in Arm.allCases {
            try await search(arm.ownQuery, in: first)
            try await search(arm.otherQuery, in: second)
            let session = first.shownSession
            var perCall: [Double] = []
            for _ in 0 ..< 5 {
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0 ..< 400 {
                    first.restartActiveWorkspaceSearchAfterRelevantEdit(in: session)
                }
                perCall.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 400 / 1000)
            }
            print(String(format: "PROBE call %@ us=%.3f", arm.rawValue, perCall.sorted()[2]))
        }
        for arm in Arm.allCases {
            report("burst", arm, burst[arm] ?? [], refreshes: refreshes[arm] ?? 0)
            for pause in pauses {
                report("pause\(pause)", arm, afterPause[pause]?[arm] ?? [], refreshes: refreshes[arm] ?? 0)
            }
            let longest = (stalls[arm] ?? []).map(\.longest).sorted()
            let blocked = (stalls[arm] ?? []).map(\.blocked).sorted()
            print(String(
                format: "PROBE stall %@ longest=%.3f blocked=%.3f",
                arm.rawValue, longest[longest.count / 2], blocked[blocked.count / 2]
            ))
        }
        try await search(nil, in: first)
        try await search(nil, in: second)
        first.autosaveTask?.cancel()
    }

    // MARK: - Steps

    private func measureKey(_ typed: Mounted) async -> Sample {
        var sample = Sample()
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let start = DispatchTime.now().uptimeNanoseconds
        typed.textView.insertText("a", replacementRange: .notFound)
        sample.insert = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        await Task.yield()
        typed.host.layoutSubtreeIfNeeded()
        typed.window.displayIfNeeded()
        CATransaction.flush()
        sample.settled = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        sample.cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1_000_000
        return sample
    }

    /// How long the main thread keeps other work waiting: the longest wait, and the sum of all
    /// waits over 4 ms.
    private func mainThreadStall(for duration: Duration) async -> (longest: Double, blocked: Double) {
        await Task.detached(priority: .userInteractive) {
            let end = ContinuousClock.now.advanced(by: duration)
            var longest = 0.0
            var blocked = 0.0
            while ContinuousClock.now < end {
                let start = DispatchTime.now().uptimeNanoseconds
                await MainActor.run {}
                let wait = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                longest = max(longest, wait)
                if wait > 4 { blocked += wait }
                try? await Task.sleep(for: .milliseconds(1))
            }
            return (longest, blocked)
        }.value
    }

    private func search(_ pattern: String?, in facade: AppState) async throws {
        facade.selectWorkspaceSidebarMode(.search)
        facade.updateWorkspaceSearchQueryText(pattern ?? "")
        try await wait("the search for \(pattern ?? "nothing") settles") {
            guard let pattern else { return facade.workspaceSearchState.activeQuery == nil }
            return facade.workspaceSearchState.activeQuery?.pattern == pattern
                && facade.workspaceSearchState.phase == .completed
        }
    }

    private func report(_ phase: String, _ arm: Arm, _ samples: [Sample], refreshes: UInt64) {
        func line(_ name: String, _ values: [Double]) -> String {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return "\(name)=none" }
            let median = sorted[sorted.count / 2]
            let high = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
            return String(format: "%@ med=%.3f p95=%.3f max=%.3f", name, median, high, sorted[sorted.count - 1])
        }
        print(
            "PROBE \(phase) \(arm.rawValue) n=\(samples.count) refreshes=\(refreshes)",
            line("insert", samples.map(\.insert)),
            line("settled", samples.map(\.settled)),
            line("cpu", samples.map(\.cpu))
        )
    }

    // MARK: - Setup

    private func makeFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedFolderSearchTyping-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = Bundle(for: Self.self)
        let large = try XCTUnwrap(bundle.url(forResource: "large-1mb", withExtension: "md", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: large, to: root.appendingPathComponent("large.md"))
        for index in 0 ..< 200 {
            let word = index % 5 == 0 ? "needle" : "thread"
            let body = "# Note \(index)\n\n" + String(repeating: "Plain words on a line of text.\n", count: 60) + "\(word)\n"
            try Data(body.utf8).write(to: root.appendingPathComponent("note-\(index).md"))
        }
        return root
    }

    private func open(_ root: URL, showing name: String, in facade: AppState) async throws {
        try facade.openWorkspace(url: root, rememberAsLastOpened: false)
        try await wait("the folder installs") {
            facade.workspaceInstalledCaptureGeneration == facade.workspaceGeneration
                && facade.workspaceSearchRootAuthority != nil && facade.workspaceTree != nil
        }
        facade.workspaceWatcher?.stop()
        facade.openWorkspaceFile(root.appendingPathComponent(name))
        try await wait("\(name) opens") { facade.shownSession.fileURL?.lastPathComponent == name }
        XCTAssertNil(facade.presentedError)
        facade.storeLayoutMode(.sourceOnly)
    }

    private func mount(_ facade: AppState, originX: CGFloat) async throws -> Mounted {
        let frame = NSRect(x: originX, y: 0, width: 940, height: 700)
        let controller = NSHostingController(
            rootView: WorkspaceWindow().environmentObject(facade).frame(width: frame.width, height: frame.height)
        )
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        windows.append(window)
        var found: MarkdownSTTextView?
        try await wait("the editor mounts") {
            controller.view.layoutSubtreeIfNeeded()
            found = Self.editor(in: controller.view)
            return found?.text == facade.shownSession.text
        }
        return try Mounted(window: window, host: controller.view, textView: XCTUnwrap(found))
    }

    private static func editor(in view: NSView) -> MarkdownSTTextView? {
        if let view = view as? MarkdownSTTextView { return view }
        for subview in view.subviews {
            if let found = editor(in: subview) { return found }
        }
        return nil
    }

    private func wait(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(description)")
        throw CancellationError()
    }
}

/// Keeps the probe out of the saved last file and recent items.
private final class NoStoredFiles: LastOpenedFilePersisting {
    func save(_: URL) throws {}
    func restore() throws -> URL? { nil }
}

private final class NoRecentItems: RecentItemPersisting {
    func save(_: URL) throws {}
    func restore() throws -> [URL] { [] }
}
