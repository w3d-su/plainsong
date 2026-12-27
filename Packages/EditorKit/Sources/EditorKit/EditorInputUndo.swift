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
        case suspended(UndoManager, [CoordinatorNotificationObserver])
    }

    private var state = State.idle

    func perform(_ input: () -> Void) {
        // One key event can run several commands. Resume registration as soon as
        // the refused one returns, before the next one begins.
        resumeRegistration()
        let previous = state
        state = .handling
        defer {
            resumeRegistration()
            state = previous
        }
        input()
    }

    /// STTextView is done with a refused edit once another begins. Leaving that next
    /// edit unregistered would shift every earlier undo range if App accepts it.
    func resumeRegistration() {
        guard case let .suspended(manager, _) = state else { return }
        guard !manager.isUndoing, !manager.isRedoing else { return }
        restoreRegistration()
    }

    private func restoreRegistration() {
        guard case let .suspended(manager, _) = state else { return }
        manager.enableUndoRegistration()
        state = .handling
    }

    func suppressRejectedInput(in view: STTextView) -> Bool {
        guard let manager = view.undoManager, !manager.isUndoing, !manager.isRedoing else { return false }
        switch state {
        case .idle: return false
        case .suspended: return true
        case .handling: break
        }
        view.breakUndoCoalescing()
        if manager.isUndoRegistrationEnabled {
            manager.disableUndoRegistration()
            // A second command in this input can be Undo or Redo. Restore our
            // suspension before Foundation decides whether to open an inverse
            // group. Waiting until the replay callback can unbalance the group.
            let observers = [Notification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange].map { name in
                CoordinatorNotificationObserver(NotificationCenter.default.addObserver(
                    forName: name, object: manager, queue: nil
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.restoreRegistration() }
                })
            }
            state = .suspended(manager, observers)
        }
        return true
    }
}
