import AppKit
import Foundation
import MarkdownCore
import os
import STTextView

/// Production App installs these so `STTextView` responder-chain selectors open the
/// find bar without EditorKit importing App.
@MainActor
public enum EditorFindActionHooks {
    public static var showFind: ((NSWindow?) -> Void)?
    public static var findNext: ((NSWindow?) -> Void)?
    public static var findPrevious: ((NSWindow?) -> Void)?
    public static var useSelectionForFind: ((NSWindow?) -> Void)?
    public static var cancelFind: ((NSWindow?) -> Bool)?
}

/// A find command App can send to the focused editor.
public enum EditorFindCommand: Equatable, Sendable {
    case show, next, previous, useSelection
}

/// Sends find commands down the AppKit responder chain without exposing `STTextView`.
@MainActor
public enum EditorFindCommandDispatcher {
    @discardableResult
    public static func send(_ command: EditorFindCommand) -> Bool {
        let target = NSApplication.shared.target(forAction: selector(for: command), to: nil, from: nil)
        guard let editor = target as? NSView,
              isDeliverable(toEditorIn: editor.window, keyWindow: EditorReplaceCommandDispatcher.keyWindow)
        else { return false }
        return send(command, to: editor)
    }

    static func isDeliverable(toEditorIn editorWindow: NSWindow?, keyWindow: NSWindow?) -> Bool {
        guard let editorWindow else { return false }
        var window = keyWindow
        var remaining = 16
        while let candidate = window, remaining > 0 {
            if candidate === editorWindow { return true }
            window = candidate.sheetParent ?? candidate.parent
            remaining -= 1
        }
        return false
    }

    @discardableResult
    static func send(_ command: EditorFindCommand, to target: AnyObject?) -> Bool {
        NSApplication.shared.sendAction(selector(for: command), to: target, from: nil)
    }

    static func selector(for command: EditorFindCommand) -> Selector {
        switch command {
        case .show: #selector(STTextView.plainsongShowFind(_:))
        case .next: #selector(STTextView.plainsongFindNext(_:))
        case .previous: #selector(STTextView.plainsongFindPrevious(_:))
        case .useSelection: #selector(STTextView.plainsongUseSelectionForFind(_:))
        }
    }
}

/// Immutable document binding observed by in-document find.
public struct EditorFindDocumentBinding: Equatable, Sendable {
    public let identity: EditorDocumentIdentity?
    public let text: String
    public let revision: UInt64

    public init(identity: EditorDocumentIdentity?, text: String, revision: UInt64) {
        self.identity = identity
        self.text = text
        self.revision = revision
    }

    public static let empty = EditorFindDocumentBinding(identity: nil, text: "", revision: 0)
}

enum EditorFindScheduleReason: Equatable {
    case query, patternOnly, edit, rebind
    case replacement(resumeUTF16: Int)

    var emitsNavigationOnCompletion: Bool {
        switch self {
        case .query, .replacement: true
        case .patternOnly, .edit, .rebind: false
        }
    }
}

/// Test seam: holds off-main match work until `release()` for deterministic stale-completion races.
final class EditorFindMatchHold: Sendable {
    private struct State {
        var isHeld = true
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var waiterCount: Int {
        state.withLock { $0.waiters.count }
    }

    func waitIfHeld() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeImmediately = state.withLock { current -> Bool in
                if current.isHeld {
                    current.waiters.append(continuation)
                    return false
                }
                return true
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func release() {
        let pending = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            current.isHeld = false
            let waiters = current.waiters
            current.waiters = []
            return waiters
        }
        for waiter in pending {
            waiter.resume()
        }
    }
}

#if DEBUG
    @MainActor
    enum EditorFindSpike {
        private(set) static var fireCount: UInt64 = 0
        private(set) static var lastFireDate: Date?
        private(set) static var lastOriginatingWindowNumber: Int?

        static func reset() {
            fireCount = 0; lastFireDate = nil; lastOriginatingWindowNumber = nil
        }

        static func recordFire(window: NSWindow? = nil) {
            fireCount &+= 1; lastFireDate = Date(); lastOriginatingWindowNumber = window?.windowNumber
        }
    }
#endif

@MainActor
extension STTextView {
    @objc func plainsongShowFind(_: Any?) {
        #if DEBUG
            EditorFindSpike.recordFire(window: window)
        #endif
        EditorFindActionHooks.showFind?(window)
    }

    @objc func plainsongFindNext(_: Any?) {
        EditorFindActionHooks.findNext?(window)
    }

    @objc func plainsongFindPrevious(_: Any?) {
        EditorFindActionHooks.findPrevious?(window)
    }

    @objc func plainsongUseSelectionForFind(_: Any?) {
        EditorFindActionHooks.useSelectionForFind?(window)
    }
}

@MainActor
final class EditorFindMatchWorker {
    enum Replacement: Sendable {
        case one(EditorReplaceOneMatchPlan)
        case batch(EditorReplaceBatchPlan, TextSearchMatch?, Int, Int)

        var resumeUTF16: Int {
            switch self {
            case let .one(plan): plan.resumeUTF16
            case let .batch(_, _, _, anchor): anchor
            }
        }

        nonisolated func continuation(postWriteSource: String) -> EditorReplaceContinuation {
            switch self {
            case let .one(plan):
                EditorReplaceContinuationPlanning.afterOneReplace(plan: plan, postWriteSource: postWriteSource)
            case let .batch(plan, match, caret, _):
                EditorReplaceContinuationPlanning.afterBatch(
                    plan: plan, preWriteCurrentMatch: match,
                    preWriteCaretUTF16: caret, postWriteSource: postWriteSource
                )
            }
        }
    }

    struct Request {
        let binding: EditorFindDocumentBinding
        let generation: UInt64
        let hold: EditorFindMatchHold?
        let forceMain: Bool
    }

    private struct Fence: Equatable {
        let documentIdentity: EditorDocumentIdentity?
        let sourceRevision: UInt64
        let queryGeneration: UInt64
    }

    private var matchTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?

    deinit {
        matchTask?.cancel()
        debounceTask?.cancel()
    }

    func cancel() -> Bool {
        let hadWork = debounceTask != nil || matchTask != nil
        debounceTask?.cancel(); debounceTask = nil
        matchTask?.cancel(); matchTask = nil
        return hadWork
    }

    func schedule<Owner: AnyObject, Work>(
        owner: Owner, work: Work, debounce: UInt64, run: @escaping @MainActor (Owner, Work) -> Void
    ) {
        debounceTask = Task { @MainActor [weak owner] in
            if debounce > 0 { try? await Task.sleep(nanoseconds: debounce) }
            guard !Task.isCancelled, let owner else { return }
            run(owner, work)
        }
    }

    func start<Owner: AnyObject, Output: Sendable>(
        owner: Owner,
        request: Request,
        compute: @escaping @Sendable () -> Output,
        current: @escaping @MainActor (Owner) -> (EditorFindDocumentBinding, UInt64),
        apply: @escaping @MainActor (Owner, Output, Bool, Bool) -> Void
    ) {
        let fence = Fence(
            documentIdentity: request.binding.identity,
            sourceRevision: request.binding.revision,
            queryGeneration: request.generation
        )
        let hold = request.hold
        let forceMain = request.forceMain
        matchTask?.cancel()
        matchTask = Task { @MainActor [weak owner] in
            let result: (output: Output, ranOffMain: Bool)
            if forceMain {
                if let hold { await hold.waitIfHeld() }
                result = (compute(), pthread_main_np() == 0)
            } else {
                result = await Task.detached(priority: .userInitiated) {
                    if let hold { await hold.waitIfHeld() }
                    return (compute(), pthread_main_np() == 0)
                }.value
            }
            guard let owner else { return }
            let (binding, generation) = current(owner)
            let currentFence = Fence(
                documentIdentity: binding.identity, sourceRevision: binding.revision, queryGeneration: generation
            )
            apply(owner, result.output, result.ranOffMain, currentFence == fence)
        }
    }
}
