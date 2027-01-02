import CoreServices
import Foundation
import WorkspaceCore

/// FSEvents workspace watcher with single-stage `DispatchSourceTimer` debounce and cap.
public final class WorkspaceEventWatcher: @unchecked Sendable {
    private static let teardownQueue = DispatchQueue(label: "Plainsong.workspace-events.teardown")

    private let rootURL: URL
    private let debounceNS, maxDelayNS: UInt64
    private let eventHandler: @Sendable () -> Void
    private let queue = DispatchQueue(label: "Plainsong.workspace-events")
    private let queueMarker = DispatchSpecificKey<Void>()

    /// Changed only by `start()` and `stop()` on the caller's thread, not under `queue`.
    private var stream: FSEventStreamRef?
    private var debounceTimer: DispatchSourceTimer?
    /// Uptime of the first delivered batch the handler has not run for yet.
    private var pendingSince: UInt64?
    private var filter: WorkspaceEventPathFilter?
    private var stopped = true

    /// `true` before `start()` and after `stop()` returns. Once `stop()` returns, no
    /// `eventHandler` invocation can begin: `stop()` is a hard boundary, not a hint.
    public var isStopped: Bool {
        runOnQueue { stopped }
    }

    public init(
        rootURL: URL, debounceNanoseconds: UInt64 = 300_000_000, maximumDelayNanoseconds: UInt64 = 2_000_000_000,
        eventHandler: @escaping @Sendable () -> Void
    ) {
        (self.rootURL, self.eventHandler) = (rootURL.standardizedFileURL, eventHandler)
        (debounceNS, maxDelayNS) = (debounceNanoseconds, max(maximumDelayNanoseconds, debounceNanoseconds))
        queue.setSpecific(key: queueMarker, value: ())
    }

    deinit { stop() }

    /// Runs `work` serialized on `queue`. Safe to call from `queue` itself, so the
    /// debounce timer and `deinit` cannot deadlock against an in-flight callback.
    private func runOnQueue<T>(_ work: () -> T) -> T {
        DispatchQueue.getSpecific(key: queueMarker) != nil ? work() : queue.sync(execute: work)
    }

    /// Replaces the filter batches are matched against; `nil` makes every batch count.
    /// Takes effect for batches delivered after it returns.
    public func setEventPathFilter(_ filter: WorkspaceEventPathFilter?) {
        runOnQueue { self.filter = filter }
    }

    public func start() {
        guard stream == nil else { return }
        // The stream owns a box that holds the watcher weakly. A callback already on `queue`
        // while the last reference goes away then loads `nil` instead of retaining an object
        // that is being deinitialized.
        let box = Unmanaged.passRetained(WeakWatcherBox(self))
        defer { box.release() }
        var ctx = FSEventStreamContext(
            version: 0, info: box.toOpaque(),
            retain: { $0.map {
                _ = Unmanaged<WeakWatcherBox>.fromOpaque($0).retain()
                return $0
            } },
            release: { if let info = $0 { Unmanaged<WeakWatcherBox>.fromOpaque(info).release() } }, copyDescription: nil
        )
        let flags =
            UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer |
                kFSEventStreamCreateFlagUseCFTypes)
        let latency = min(0.05, Double(debounceNS) / 1_000_000_000)
        guard let ref = FSEventStreamCreate(
            nil, Self.eventCallback, &ctx, [rootURL.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
        ) else { return }
        stream = ref
        FSEventStreamSetDispatchQueue(ref, queue)
        // Accept events before the stream starts delivering so the earliest batch
        // after a `stop()`/`start()` cycle is not dropped.
        runOnQueue { stopped = false }
        if !FSEventStreamStart(ref) { stop() }
    }

    public func stop() {
        if let active = stream {
            stream = nil
            if DispatchQueue.getSpecific(key: queueMarker) != nil {
                nonisolated(unsafe) let ref = active
                Self.teardownQueue.async { Self.tearDown(ref) }
            } else { Self.tearDown(active) }
        }
        runOnQueue {
            stopped = true
            debounceTimer?.cancel()
            (debounceTimer, pendingSince) = (nil, nil)
        }
    }

    private static func tearDown(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func handle(_ events: [WorkspaceEventPathFilter.Event]) {
        guard !stopped, filter?.isRelevant(events) ?? true else { return }
        debounceTimer?.cancel()
        debounceTimer = nil
        let now = DispatchTime.now().uptimeNanoseconds, first = pendingSince ?? now
        pendingSince = first
        let (deadline, overflow) = first.addingReportingOverflow(maxDelayNS)
        if !overflow, deadline <= now {
            pendingSince = nil
            eventHandler()
            return
        }
        let delay = min(debounceNS, overflow ? debounceNS : (deadline - now))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: now &+ delay))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            debounceTimer?.cancel()
            (debounceTimer, pendingSince) = (nil, nil)
            eventHandler()
        }
        debounceTimer = timer
        timer.resume()
    }

    /// `@testable` seam: behaves like a delivered FSEvents batch — debounce, then the
    /// handler — without depending on real filesystem event timing.
    func simulateDeliveredEventForTesting() {
        simulateDeliveredEventsForTesting([])
    }

    /// `@testable` seam for a batch with specific paths and flags.
    func simulateDeliveredEventsForTesting(_ events: [WorkspaceEventPathFilter.Event]) {
        queue.async { [weak self] in self?.handle(events) }
    }

    /// `@testable` seam: a batch that arrives after an unseen batch has waited this long.
    func simulateDeliveredEventForTesting(pendingSinceNanosecondsAgo age: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            pendingSince = DispatchTime.now().uptimeNanoseconds &- age
            handle([])
        }
    }

    private static let eventCallback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
        guard let info,
              let watcher = Unmanaged<WeakWatcherBox>.fromOpaque(info).takeUnretainedValue().watcher else { return }
        let paths = Unmanaged<CFArray>.fromOpaque(rawPaths).takeUnretainedValue() as? [String] ?? []
        watcher.handle((0 ..< count).map { .init(path: $0 < paths.count ? paths[$0] : nil, flags: flags[$0]) })
    }
}

private final class WeakWatcherBox {
    weak var watcher: WorkspaceEventWatcher?
    init(_ watcher: WorkspaceEventWatcher) {
        self.watcher = watcher
    }
}

/// Which delivered paths can change what the workspace shows.
///
/// With "Show all files" off the scan skips ignored directories (`node_modules`, `.git`,
/// `dist`, …) except the chain down to an open document. A batch whose every path lies in
/// such a skipped subtree changes neither the tree nor an open document, so it is not
/// delivered: a dev server rewriting `node_modules/.vite` no longer triggers a full rescan.
/// Any path outside the root, an event without a path, and every rescan, drop, mount or
/// root-change flag always count.
public struct WorkspaceEventPathFilter: Sendable {
    public struct Event: Sendable, Equatable {
        public let path: String?
        public let flags: FSEventStreamEventFlags
        public init(path: String?, flags: FSEventStreamEventFlags = 0) {
            (self.path, self.flags) = (path, flags)
        }
    }

    private static let alwaysRelevant = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
    )
    private static let fileFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile),
                       dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)

    /// The root's path spellings, each ending in `/` (FSEvents reports resolved paths).
    private let rootPrefixes: [String]
    private let pruning: PreparedScanPruning

    public init(rootURL: URL, pruning: WorkspaceScanPruning) {
        var seen = Set<WorkspacePathByteKey>()
        rootPrefixes = [rootURL.standardizedFileURL, rootURL.resolvingSymlinksInPath()]
            .map { $0.path(percentEncoded: false) }
            .map { $0.hasTrailingPathSeparator ? $0 : $0 + "/" }
            .filter { seen.insert(.init($0)).inserted }
        self.pruning = .init(pruning)
    }

    func isRelevant(_ events: [Event]) -> Bool {
        guard pruning.isActive, !events.isEmpty else { return true }
        return events.contains { ev in
            guard ev.flags & Self.alwaysRelevant == 0, let path = ev.path else { return true }
            return isRelevant(
                path: path,
                isRegularFileLeaf: (ev.flags & Self.fileFlag) != 0 && (ev.flags & Self.dirFlag) == 0
            )
        }
    }

    func isRelevant(path: String, isRegularFileLeaf: Bool = false) -> Bool {
        guard pruning.isActive,
              let pfx = rootPrefixes.first(where: { path.utf8.starts(with: $0.utf8) }) else { return true }
        let parts = (String(path.utf8.dropFirst(pfx.utf8.count)) ?? "")
            .splitOnPathSeparator(omittingEmptySubsequences: true)
        let dirs = isRegularFileLeaf ? parts.dropLast() : parts[...]
        guard dirs.contains(where: { WorkspaceIgnoredDirectories.contains(String($0)) }) else { return true }
        return pruning.isRetainedOrAncestor(parts.joined(separator: "/"))
    }
}
