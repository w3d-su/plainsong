import AppKit
import STTextView

extension MarkdownTextViewCoordinator {
    func undoManager(for _: STTextView) -> UndoManager? {
        multiRangeUndo
    }

    /// STTextView edits in place and registers each inverse after its delegate returns.
    /// Keep those actions off the live stack until App accepts the complete command.
    /// Opening a group on the live stack would already erase a pending Redo.
    func performMultiRangeEdit(in view: MarkdownSTTextView, _ edit: () -> Void) -> Bool {
        view.inputUndo.resumeRegistration()
        let actions = UndoManager()
        actions.groupsByEvent = false
        if view.undoManager?.isUndoRegistrationEnabled == false {
            actions.disableUndoRegistration()
        }
        return performMultiRangeEdit(in: view, actions: actions) {
            actions.beginUndoGrouping()
            edit()
            actions.endUndoGrouping()
        }
    }

    private func performMultiRangeEdit(
        in view: MarkdownSTTextView, actions: UndoManager, _ edit: () -> Void
    ) -> Bool {
        let history = view.undoManager
        let replaying = history?.isUndoing == true || history?.isRedoing == true
        guard view.canPerformDirectEdit, !isUpdating, multiRangeUndo == nil,
              preflightTextMutation(in: view)
        else {
            if replaying { discardSourceHistory(in: view) }
            return false
        }

        let selections = view.textLayoutManager.textSelections
        view.breakUndoCoalescing()
        multiRangeUndo = actions
        withWriterAuthorizedTextMutation(in: view, edit)
        multiRangeUndo = nil
        pendingDeletionOffsets.removeAll()
        isNextNativeEditPreflighted = false
        defer {
            view.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            imageThumbnailPresentationController.documentTextDidChange(in: view)
            publishObservedSelection(view.selectedRange())
            reportVisibleRangeIfNeeded(in: view)
            schedulePendingNavigationAfterInput(in: view)
            scheduleDirectHighlight(in: view)
            scheduleDeferredDocumentTransitionRetry()
        }
        guard !isNativeSourceSynchronized else { return true }

        // No STTextView edit remains on the call stack. Rollback now cannot invalidate
        // a later caret's range or leave a late registration on the live manager.
        switch publishNativeSource(in: view) {
        case .accepted, .unchanged:
            if let history, history.isUndoRegistrationEnabled, actions.canUndo || actions.canRedo {
                registerMultiRangeUndo(actions, in: view, history: history)
            }
            return true
        case .replaced:
            return true
        case let .rejected(restored, preservesHistory):
            if preservesHistory {
                isUpdating = true
                view.textLayoutManager.textSelections = selections
                isUpdating = false
                // Assigning textSelections posts a notification but does not request
                // STTextView's selection overlay layout, even on a no-op rollback.
                view.needsLayout = true
                view.needsDisplay = true
                if replaying { discardSourceHistory(in: view) }
            } else if !restored {
                discardSourceHistory(in: view)
            }
            return false
        }
    }

    /// Two carets in one word or line may both delete through the same boundary.
    /// STTextView checks all the ranges up front, then uses their original offsets
    /// in descending order. A second overlapping deletion can reach past the end.
    func authorizeMultiRangeReplacement(
        _ range: NSTextRange, with replacement: String?, in textView: STTextView
    ) -> Bool {
        guard writerAuthorizedTextView === textView, writerAuthorizedTextMutationDepth > 0 else { return false }
        guard replacement == "", !range.isEmpty else { return true }
        let proposed = NSRange(range, in: textView.textContentManager)
        guard let offsets = Range(proposed), !pendingDeletionOffsets.intersects(integersIn: offsets) else {
            return false
        }
        pendingDeletionOffsets.insert(integersIn: offsets)
        return true
    }

    /// Replay through the same publication boundary. STTextView writes its inverse
    /// into the private manager, so the live history needs just one action each way.
    private func registerMultiRangeUndo(
        _ actions: UndoManager, in view: MarkdownSTTextView, history: UndoManager
    ) {
        history.beginUndoGrouping()
        history.registerUndo(withTarget: view) { [weak self] view in
            MainActor.assumeIsolated {
                guard let self, view.textDelegate === self else { return }
                _ = self.performMultiRangeEdit(in: view, actions: actions) {
                    if actions.canUndo {
                        actions.undo()
                    } else {
                        actions.redo()
                    }
                }
            }
        }
        history.endUndoGrouping()
    }
}
