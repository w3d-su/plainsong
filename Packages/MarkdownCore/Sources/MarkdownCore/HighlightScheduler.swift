import Foundation

/// One debounced highlight runner: at most one parse executes, with at most one newer request waiting.
@MainActor
public final class HighlightScheduler {
    public typealias Debounce = @Sendable () async -> Bool
    private let debounce: Debounce
    public private(set) var isActive = true
    private var waiting: Task<Void, Never>?, pending: (@MainActor () async -> Void)?
    private var request: Task<Void, Never>?, runner: Task<Void, Never>?
    public private(set) var epoch: UInt64 = 0

    public init(debounce: @escaping Debounce) {
        self.debounce = debounce
    }

    public static func productionDebounce() async -> Bool {
        await (try? Task.sleep(nanoseconds: 20_000_000)) != nil && !Task.isCancelled
    }

    public func restart(apply: @escaping @MainActor (UInt64) async -> Void) {
        guard isActive else { return }
        waiting?.cancel()
        pending = nil
        request?.cancel()
        let captured = epoch, debounce = debounce
        waiting = Task { @MainActor [weak self] in
            guard await debounce(), !Task.isCancelled, let self, isActive, epoch == captured else { return }
            pending = {
                guard !Task.isCancelled, self.epoch == captured else { return }
                await apply(captured)
            }
            guard runner == nil else { return }
            runner = Task { @MainActor in
                while let op = self.pending {
                    self.pending = nil
                    let next = Task { @MainActor in await op() }
                    self.request = next
                    await next.value
                    self.request = nil
                }
                self.runner = nil
            }
        }
    }

    public func activate() {
        isActive = true
    }

    /// Hide or unmount. Queued work is dropped and a late result cannot match `epoch`.
    public func cancel() {
        isActive = false
        invalidateInFlight()
    }

    /// Reconciliation floor. Stays active so the caller can schedule the replacement parse.
    public func invalidateInFlight() {
        epoch &+= 1
        waiting?.cancel()
        waiting = nil
        pending = nil
        request?.cancel()
    }
}
