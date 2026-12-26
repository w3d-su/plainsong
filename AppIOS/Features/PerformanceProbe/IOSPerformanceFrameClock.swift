import QuartzCore
import UIKit

/// Two main-thread observations the probe times a keystroke against: the end of the run
/// loop turn that committed it, and the next display refresh. Both read the same clock as
/// `CACurrentMediaTime()`.
@MainActor
final class IOSPerformanceFrameClock: NSObject {
    private let screen: UIScreen?
    private var link: CADisplayLink?
    private var refreshWaiters: [(after: CFTimeInterval, continuation: CheckedContinuation<CFTimeInterval, Never>)] = []
    private var commitWaiters: [(
        id: UUID,
        observer: CFRunLoopObserver,
        continuation: CheckedContinuation<CFTimeInterval, Never>
    )] = []
    private(set) var lastFrameInterval: CFTimeInterval?

    let maximumFramesPerSecond: Int

    init(screen: UIScreen?) {
        self.screen = screen
        maximumFramesPerSecond = screen?.maximumFramesPerSecond ?? 60
    }

    func start() {
        guard link == nil else { return }
        let selector = #selector(tick(_:))
        let link = screen?.displayLink(withTarget: self, selector: selector) ??
            CADisplayLink(target: self, selector: selector)
        // Ask for the panel's full rate. An iPhone grants more than 60 Hz only when the
        // app's Info.plist opts in; `lastFrameInterval` records what was granted.
        let maximum = Float(maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        let now = CACurrentMediaTime()
        let commits = commitWaiters
        commitWaiters = []
        for waiter in commits {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), waiter.observer, .commonModes)
            waiter.continuation.resume(returning: now)
        }
        let waiters = refreshWaiters
        refreshWaiters = []
        for waiter in waiters {
            waiter.continuation.resume(returning: now)
        }
    }

    /// Returns when the main run loop is about to sleep, after Core Animation's own
    /// before-waiting observer committed the pending transaction. Layout and drawing for
    /// an edit made in this turn are done by then.
    func afterCommit() async -> CFTimeInterval {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: CACurrentMediaTime())
                    return
                }
                let created = CFRunLoopObserverCreateWithHandler(
                    kCFAllocatorDefault,
                    CFRunLoopActivity.beforeWaiting.rawValue,
                    false,
                    CFIndex.max
                ) { [weak self] _, _ in
                    MainActor.assumeIsolated {
                        self?.resolveCommitWaiter(id, time: CACurrentMediaTime())
                    }
                }
                guard let observer = created else {
                    continuation.resume(returning: CACurrentMediaTime())
                    return
                }
                commitWaiters.append((id: id, observer: observer, continuation: continuation))
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveCommitWaiter(id, time: CACurrentMediaTime())
            }
        }
    }

    private func resolveCommitWaiter(_ id: UUID, time: CFTimeInterval) {
        guard let index = commitWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = commitWaiters.remove(at: index)
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), waiter.observer, .commonModes)
        waiter.continuation.resume(returning: time)
    }

    /// The timestamp of the first display refresh at or after `time`.
    func refresh(atOrAfter time: CFTimeInterval) async -> CFTimeInterval {
        guard link != nil else { return CACurrentMediaTime() }
        return await withCheckedContinuation { continuation in
            refreshWaiters.append((time, continuation))
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        lastFrameInterval = link.targetTimestamp - link.timestamp
        guard !refreshWaiters.isEmpty else { return }
        var waiting: [(after: CFTimeInterval, continuation: CheckedContinuation<CFTimeInterval, Never>)] = []
        for waiter in refreshWaiters {
            if link.timestamp >= waiter.after {
                waiter.continuation.resume(returning: link.timestamp)
            } else {
                waiting.append(waiter)
            }
        }
        refreshWaiters = waiting
    }
}
