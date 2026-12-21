import AppKit
import STTextView

/// STTextView registers an edit after the publication callback returns. A refused
/// keystroke or IME commit that restored its exact base must not register that
/// edit, clear a pending Redo, or join the next typing group.
@MainActor
final class EditorInputUndo {
    private enum State {
        case idle
        case handling
        case suspended(UndoManager)
    }

    private var state = State.idle

    func perform(_ input: () -> Void) {
        // One key event can call insertText more than once. Resume registration
        // as soon as the refused insertion returns, before the next one begins.
        let previous = state
        state = .handling
        defer {
            if case let .suspended(manager) = state { manager.enableUndoRegistration() }
            state = previous
        }
        input()
    }

    func suppressRejectedInput(in view: STTextView) -> Bool {
        guard let manager = view.undoManager, !manager.isUndoing, !manager.isRedoing else { return false }
        switch state {
        case .idle: return false
        case .suspended: return true // One insertion can be refused at several carets.
        case .handling: break
        }
        view.breakUndoCoalescing()
        if manager.isUndoRegistrationEnabled {
            manager.disableUndoRegistration()
            state = .suspended(manager)
        }
        return true
    }
}
