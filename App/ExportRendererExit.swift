import AppKit
import os

/// A one-use rendezvous between character edits and the worker's blocking I/O queue.
/// STTextView can wait on the window server while hiding the pointer at keyDown.
/// A character edit occurs after that call, so prefer exiting just after an edit.
final class ExportRendererExit: Sendable {
    private enum Phase {
        case idle
        case editing(ObjectIdentifier, last: ContinuousClock.Instant, interval: Duration?)
        case waiting(ObjectIdentifier)
        case released
    }

    private let phase = OSAllocatedUnfairLock(initialState: Phase.idle)
    private let release = DispatchSemaphore(value: 0)
    private let now: @Sendable () -> ContinuousClock.Instant
    private let wait: @Sendable (DispatchSemaphore) -> DispatchTimeoutResult

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         wait: @escaping @Sendable (DispatchSemaphore) -> DispatchTimeoutResult = {
             $0.wait(timeout: .now() + .milliseconds(100))
         })
    {
        self.now = now
        self.wait = wait
    }

    /// Listen only during capture. A second window can be receiving input while the
    /// exported session stays unchanged. Never queue background storage work on main.
    func observeEdits() -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: nil, queue: nil
        ) { [weak self] notification in
            guard let self, Thread.isMainThread, let storage = notification.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            recordEdit(in: ObjectIdentifier(storage), at: now())
        }
    }

    func recordEdit(in storage: ObjectIdentifier, at instant: ContinuousClock.Instant) {
        let shouldSignal = phase.withLock { phase in
            switch phase {
            case let .editing(previous, last, interval) where previous == storage:
                // One action may perform multiple storage transactions. Keep the
                // last meaningful interval, if any, across a burst of notifications.
                let gap = instant - last
                phase = .editing(storage, last: instant, interval: gap < .milliseconds(16) ? interval : gap)
            case .idle, .editing:
                phase = .editing(storage, last: instant, interval: nil)
            case let .waiting(expected) where expected == storage:
                phase = .released
                return true
            case .waiting, .released:
                break
            }
            return false
        }
        if shouldSignal { release.signal() }
    }

    func cancel() {
        let shouldSignal = phase.withLock { phase in
            defer { phase = .released }
            if case .waiting = phase { return true }
            return false
        }
        if shouldSignal { release.signal() }
    }

    func arm() -> Bool {
        arm(at: now())
    }

    /// Check and arm in the same critical section so a concurrent edit or stop
    /// cannot be lost between inspecting the timestamp and beginning the wait.
    func arm(at instant: ContinuousClock.Instant) -> Bool {
        phase.withLock { phase in
            guard case let .editing(storage, last, interval?) = phase else { return false }
            let age = instant - last
            // Skip isolated changes and edits within the last typing budget.
            // Allow 50 ms either side of the predicted edit, including a key
            // already in dispatch. The observed cursor waits reached 37.5 ms.
            let untilNext = interval - age
            guard interval <= .milliseconds(200), age >= .milliseconds(16), age < .milliseconds(200),
                  untilNext >= .milliseconds(-50), untilNext <= .milliseconds(50) else { return false }
            phase = .waiting(storage)
            return true
        }
    }

    /// Called only on the worker queue after arm succeeds. One deadline even if
    /// the user keeps typing. Never wait for the editor to become idle.
    @discardableResult
    func waitForEdit() -> DispatchTimeoutResult {
        defer { phase.withLock { $0 = .released } }
        return wait(release)
    }
}
