import CoreServices
import Foundation
import WorkspaceCore

/// FSEvents workspace watcher with single-stage `DispatchSourceTimer` debounce and cap.
public final class WorkspaceEventWatcher: @unchecked Sendable {
    private static let teardownQueue = DispatchQueue(label: "Plainsong.workspace-events.teardown")

    private let rootURL: URL
    private let debounceNanoseconds: UInt64
    private let maximumDelayNanoseconds: UInt64
    private let eventHandler: @Sendable () -> Void
    private let queue = DispatchQueue(label: "Plainsong.workspace-events")
    private let queueMarker = DispatchSpecificKey<Void>()

    private var stream: FSEventStreamRef?
    private var debounceTimer: DispatchSourceTimer?
    private var pendingSince: UInt64?
    private var eventPathFilter: WorkspaceEventPathFilter?
    private var stopped = true

    public var isStopped: Bool {
        runOnQueue { stopped }
    }

    public init(
        rootURL: URL,
        debounceNanoseconds: UInt64 = 300_000_000,
        maximumDelayNanoseconds: UInt64 = 2_000_000_000,
        eventHandler: @escaping @Sendable () -> Void
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.debounceNanoseconds = debounceNanoseconds
        self.maximumDelayNanoseconds = max(maximumDelayNanoseconds, debounceNanoseconds)
        self.eventHandler = eventHandler
        queue.setSpecific(key: queueMarker, value: ())
    }

    deinit {
        stop()
    }

    private func runOnQueue<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueMarker) != nil {
            return work()
        }
        return queue.sync(execute: work)
    }

    public func setEventPathFilter(_ filter: WorkspaceEventPathFilter?) {
        runOnQueue { eventPathFilter = filter }
    }

    public func start() {
        guard stream == nil else { return }

        let box = Unmanaged.passRetained(WeakWatcherBox(self))
        defer { box.release() }
        var context = FSEventStreamContext(
            version: 0,
            info: box.toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<WeakWatcherBox>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<WeakWatcherBox>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let flags = UInt32(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes
        )
        // Small kernel coalesce window avoids double-debouncing on top of the timer below.
        let kernelLatency = min(0.05, Double(debounceNanoseconds) / 1_000_000_000)

        guard let stream = FSEventStreamCreate(
            nil,
            WorkspaceEventWatcher.eventCallback,
            &context,
            [rootURL.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            kernelLatency,
            flags
        ) else {
            return
        }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        runOnQueue { stopped = false }
        guard FSEventStreamStart(stream) else {
            stop()
            return
        }
    }

    public func stop() {
        let activeStream = stream
        stream = nil
        if let activeStream {
            if DispatchQueue.getSpecific(key: queueMarker) != nil {
                // Never tear down an FSEventStream synchronously on its own callback queue.
                nonisolated(unsafe) let ref = activeStream
                Self.teardownQueue.async {
                    FSEventStreamStop(ref)
                    FSEventStreamInvalidate(ref)
                    FSEventStreamRelease(ref)
                }
            } else {
                FSEventStreamStop(activeStream)
                FSEventStreamInvalidate(activeStream)
                FSEventStreamRelease(activeStream)
            }
        }
        runOnQueue {
            stopped = true
            debounceTimer?.cancel()
            debounceTimer = nil
            pendingSince = nil
        }
    }

    private func handleDeliveredEvents(_ events: [WorkspaceEventPathFilter.Event]) {
        guard !stopped else { return }
        if let eventPathFilter, !eventPathFilter.isRelevant(events) { return }
        scheduleDebouncedHandler()
    }

    private func scheduleDebouncedHandler() {
        debounceTimer?.cancel()
        debounceTimer = nil

        let now = DispatchTime.now().uptimeNanoseconds
        let firstPending = pendingSince ?? now
        pendingSince = firstPending
        let (deadline, overflowed) = firstPending.addingReportingOverflow(maximumDelayNanoseconds)
        if !overflowed, deadline <= now {
            pendingSince = nil
            eventHandler()
            return
        }
        let remaining = overflowed ? debounceNanoseconds : (deadline - now)
        let delay = min(debounceNanoseconds, remaining)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: now &+ delay))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.debounceTimer?.cancel()
            self.debounceTimer = nil
            self.pendingSince = nil
            self.eventHandler()
        }
        debounceTimer = timer
        timer.resume()
    }

    func simulateDeliveredEventForTesting() {
        simulateDeliveredEventsForTesting([])
    }

    func simulateDeliveredEventsForTesting(_ events: [WorkspaceEventPathFilter.Event]) {
        queue.async { [weak self] in
            self?.handleDeliveredEvents(events)
        }
    }

    func simulateDeliveredEventForTesting(pendingSinceNanosecondsAgo age: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            pendingSince = DispatchTime.now().uptimeNanoseconds &- age
            handleDeliveredEvents([])
        }
    }

    private static let eventCallback: FSEventStreamCallback = { _, info, eventCount, eventPaths, eventFlags, _ in
        guard let info,
              let watcher = Unmanaged<WeakWatcherBox>.fromOpaque(info).takeUnretainedValue().watcher
        else { return }
        let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
        var events: [WorkspaceEventPathFilter.Event] = []
        events.reserveCapacity(eventCount)
        for index in 0 ..< eventCount {
            events.append(.init(
                path: index < paths.count ? paths[index] : nil,
                flags: eventFlags[index]
            ))
        }
        watcher.handleDeliveredEvents(events)
    }
}

private final class WeakWatcherBox {
    weak var watcher: WorkspaceEventWatcher?
    init(_ watcher: WorkspaceEventWatcher) { self.watcher = watcher }
}

/// Filters delivered FSEvents paths against the active scan pruning policy.
public struct WorkspaceEventPathFilter: Sendable {
    public struct Event: Sendable, Equatable {
        public let path: String?
        public let flags: FSEventStreamEventFlags

        public init(path: String?, flags: FSEventStreamEventFlags = 0) {
            self.path = path
            self.flags = flags
        }
    }

    private static let alwaysRelevantFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
    )

    private static let fileFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
    private static let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)

    private let rootPrefixes: [String]
    private let pruning: PreparedScanPruning

    public init(rootURL: URL, pruning: WorkspaceScanPruning) {
        let spellings = [rootURL.standardizedFileURL, rootURL.resolvingSymlinksInPath()]
            .map { $0.path(percentEncoded: false) }
            .map { $0.hasTrailingPathSeparator ? $0 : $0 + "/" }
        var unique: [String] = []
        var seen = Set<WorkspacePathByteKey>()
        for spelling in spellings where seen.insert(WorkspacePathByteKey(spelling)).inserted {
            unique.append(spelling)
        }
        rootPrefixes = unique
        self.pruning = PreparedScanPruning(pruning)
    }

    func isRelevant(_ events: [Event]) -> Bool {
        guard pruning.isActive, !events.isEmpty else { return true }
        return events.contains { event in
            guard event.flags & Self.alwaysRelevantFlags == 0, let path = event.path else { return true }
            let isRegularFileLeaf = (event.flags & Self.fileFlag) != 0 && (event.flags & Self.dirFlag) == 0
            return isRelevant(path: path, isRegularFileLeaf: isRegularFileLeaf)
        }
    }

    func isRelevant(path: String, isRegularFileLeaf: Bool = false) -> Bool {
        guard pruning.isActive,
              let prefix = rootPrefixes.first(where: { path.utf8.starts(with: $0.utf8) })
        else { return true }
        let relativePath = String(path.utf8.dropFirst(prefix.utf8.count)) ?? ""
        let components = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true)
        let directoryComponents = isRegularFileLeaf ? components.dropLast() : components[...]
        guard directoryComponents.contains(where: { WorkspaceIgnoredDirectories.contains(String($0)) }) else {
            return true
        }
        let normalized = components.joined(separator: "/")
        return pruning.isRetainedOrAncestor(normalized)
    }
}
