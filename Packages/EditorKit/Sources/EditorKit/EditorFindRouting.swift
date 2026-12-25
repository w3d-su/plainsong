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

    var waiterCount: Int { state.withLock { $0.waiters.count } }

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
        for waiter in pending { waiter.resume() }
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

    @objc func plainsongFindNext(_: Any?) { EditorFindActionHooks.findNext?(window) }
    @objc func plainsongFindPrevious(_: Any?) { EditorFindActionHooks.findPrevious?(window) }
    @objc func plainsongUseSelectionForFind(_: Any?) { EditorFindActionHooks.useSelectionForFind?(window) }
}
