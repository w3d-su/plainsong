import AppKit
import Foundation

/// Event-driven AppKit focus coordinator replacing the duplicated 60 Hz (`180 × 16 ms`)
/// sleep-polling loops across Find, Replace, and Workspace Search.
///
/// Instead of waking up every 16 ms for up to 3 seconds, the coordinator tries immediately
/// and then suspends on an `AsyncStream` driven by AppKit window-key notifications
/// (`didBecomeKeyNotification`) and explicit view/focus triggers (`nudge()`), with a single
/// bounded deadline fallback (`deadlineNanoseconds`) for SwiftUI mount/layout transitions that
/// do not post window notifications.
@MainActor
final class AppKitFocusCoordinator {
    /// Drives one event-based focus settlement until `attempt()` returns `.done`, the task is
    /// cancelled, or `timeoutNanoseconds` elapses.
    enum AttemptOutcome {
        case done
        case retry
    }

    static func settle(
        timeoutNanoseconds: UInt64 = 3_000_000_000,
        pollFallbackNanoseconds: UInt64 = 16_000_000,
        observeWindow: NSWindow? = nil,
        attempt: @escaping @MainActor () -> AttemptOutcome
    ) async {
        if Task.isCancelled || attempt() == .done { return }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds

        let (wakes, wakeContinuation) = AsyncStream.makeStream(of: Void.self)
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: observeWindow,
            queue: .main
        ) { _ in
            wakeContinuation.yield(())
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            wakeContinuation.finish()
        }

        let timerTask = Task { @MainActor in
            var interval: UInt64 = pollFallbackNanoseconds
            while !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < deadline {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { break }
                wakeContinuation.yield(())
                if interval < 50_000_000 { interval = min(50_000_000, interval &* 2) }
            }
            wakeContinuation.finish()
        }
        defer { timerTask.cancel() }

        // Yield once immediately for same-turn AppKit responder transitions.
        await Task.yield()
        if Task.isCancelled || attempt() == .done { return }

        for await _ in wakes {
            if Task.isCancelled || attempt() == .done { return }
            if DispatchTime.now().uptimeNanoseconds >= deadline { return }
        }
    }
}
