import Foundation
import MarkdownCore

/// Cancellation belongs to preparation only. The synchronous native commit never reads it.
final class EditorReplaceBatchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var explicitCancel = false

    func cancel(explicit: Bool = false) {
        lock.lock()
        explicitCancel = explicitCancel || explicit
        cancelled = true
        lock.unlock()
    }

    var wasExplicitlyCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return explicitCancel
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Replace All's in-flight state as the bar presents it (`docs/editor-replace-gates.md` §5.3).
enum EditorReplaceActivity: Equatable {
    case idle
    /// Cancellable off-main preparation; `Preparing n / total`.
    case preparing(completed: Int, total: Int)
    /// The non-cancellable synchronous commit; `Applying…`, Cancel disabled.
    case applying
}

@MainActor
final class EditorReplaceBatchRuntime {
    private(set) var actionID: UInt64 = 0
    private(set) var replacementGeneration: UInt64 = 0
    private(set) var replacement = ""
    private(set) var cancellation: EditorReplaceBatchCancellation?
    var preparationTask: Task<Result<EditorReplacePreparedBatch, EditorReplaceBatchPreparationFailure>, Never>?
    var preparationActionID: UInt64?
    var onChunkForTesting: (@Sendable (EditorReplacePreparationChunk) -> Void)?
    var onProgressForTesting: ((EditorReplacePreparationProgress) -> Void)?
    var willCommitForTesting: (() -> Void)?
    var isPreparing = false {
        didSet { if isPreparing != oldValue { onPresentationChange?() } }
    }

    /// From the end of preparation through the synchronous commit, rendered during the one
    /// frame before the final recheck. `supersede()` clears it; only the current action's
    /// `finish` does.
    var isApplying = false {
        didSet { if isApplying != oldValue { onPresentationChange?() } }
    }

    var progress: [EditorReplacePreparationProgress] = [] {
        didSet { onPresentationChange?() }
    }

    /// Retained match total of the plan being prepared, for `Preparing 0 / total`.
    private(set) var preparationTotal = 0
    /// App publishes the bar from here; never called per editor keystroke.
    var onPresentationChange: (() -> Void)?
    var lastPreparationRanOffMain = false
    var preparationMilliseconds = 0.0
    var commitMilliseconds = 0.0
    var lastResult: EditorReplaceBatchCommandResult?

    func cancel() {
        cancellation?.cancel(explicit: true)
        supersede()
    }

    func setReplacement(_ value: String) -> Bool {
        guard !ExactSourceText.matches(replacement, value) else { return false }
        replacement = value
        precondition(replacementGeneration < .max)
        replacementGeneration += 1
        cancellation?.cancel()
        return true
    }

    func begin(total: Int = 0) -> EditorReplaceBatchCancellation {
        supersede()
        let token = EditorReplaceBatchCancellation()
        cancellation = token
        preparationTotal = total
        progress = []
        isPreparing = true
        return token
    }

    /// Preparation finished for the current plan: Cancel is withdrawn and `Applying…` shows
    /// for the one frame before the final recheck and the synchronous commit.
    func beginApplying() {
        isPreparing = false
        isApplying = true
        didBeginApplyingForTesting?()
    }

    /// Test seam: runs as `Applying…` is published, before the one-frame yield.
    var didBeginApplyingForTesting: (() -> Void)?

    /// Test seam: awaited once the Applying frame has elapsed, before the final recheck.
    /// Only synchronous code separates it from `willCommitForTesting`, so the row it sees is
    /// the row at commit; it is the last point a run-loop turn can pass with `Applying…`
    /// shown, and anything that changes while it is suspended still fails the final recheck.
    var applyingFrameDidElapseForTesting: (@MainActor () async -> Void)?

    /// Stops a plan that has not reached its synchronous commit. Commit has already cleared
    /// `isPreparing`, so this can never interrupt an admitted native write.
    func supersedeIfPreparing() {
        guard isPreparing else { return }
        supersede()
    }

    /// What the replacement row shows while an action is in flight.
    var activity: EditorReplaceActivity {
        if isApplying {
            return .applying
        }
        guard isPreparing else { return .idle }
        let latest = progress.last
        return .preparing(
            completed: latest?.completedMatchCount ?? 0,
            total: latest?.totalMatchCount ?? preparationTotal
        )
    }

    func supersede() {
        precondition(actionID < .max)
        actionID += 1
        cancellation?.cancel()
        isPreparing = false
        // A superseded action no longer owns the Applying frame.
        isApplying = false
    }

    func finish(action: UInt64, result: EditorReplaceBatchCommandResult) {
        if preparationActionID == action {
            preparationTask = nil
            preparationActionID = nil
            isPreparing = false
            cancellation = nil
            lastResult = result
        }
        guard actionID == action else { return }
        isApplying = false
        isPreparing = false
        cancellation = nil
        lastResult = result
    }

    deinit {
        cancellation?.cancel()
        preparationTask?.cancel()
    }
}
