import AppKit
import MarkdownCore
import STTextView

extension MarkdownTextViewCoordinator {
    func textViewWillChangeText(_ notification: Notification) {
        guard !isUpdating else {
            return
        }

        if let textView = notification.object as? STTextView {
            (textView as? MarkdownSTTextView)?.inputUndo.resumeRegistration()
            acquireWriterForDirectEdit(in: textView)
        }
        isChangingNativeText = true
        if let textView = notification.object as? MarkdownSTTextView {
            textView.capturePotentialMarkedTextReplacementRange(textView.selectedRange())
        }
        isNativeSourceSynchronized = false
        isUserEditing = true
    }

    func textViewDidChangeText(_ notification: Notification) {
        guard !isUpdating, let textView = notification.object as? STTextView else {
            return
        }

        defer { isChangingNativeText = false }
        if !textView.isEditable, textView.hasMarkedText(), let view = textView as? MarkdownSTTextView {
            cancelReadOnlyComposition(in: view)
            return
        }
        isUserEditing = true
        guard multiRangeUndo == nil else { return }
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
        }
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textView(
        _ textView: STTextView,
        willChangeTextIn affectedCharRange: NSTextRange,
        replacementString: String
    ) {
        guard let textView = textView as? MarkdownSTTextView else {
            return
        }
        // Every replacement, including programmatic updates, keeps the shared line index
        // (scroll sync, line numbers) in step without rescanning the document.
        textView.lineIndexCache.textWillChange(
            in: NSRange(affectedCharRange, in: textView.textContentManager),
            replacementString: replacementString
        )
        guard !isUpdating else {
            return
        }
        textView.confirmPotentialMarkedTextReplacementRange(NSRange(
            affectedCharRange,
            in: textView.textContentManager
        ))
    }

    func textView(
        _ textView: STTextView,
        shouldChangeTextIn affectedCharRange: NSTextRange,
        replacementString: String?
    ) -> Bool {
        isNextNativeEditPreflighted = false
        // STTextView checks every range before replacing any of them. A single-range
        // behavior can insert or move the selection here and cancel all other carets.
        // Use the native command for the full set and never queue per-caret completion.
        if multiRangeUndo != nil {
            return authorizeMultiRangeReplacement(affectedCharRange, with: replacementString, in: textView)
        }
        if !isUpdating, editingBehaviorGuard.isApplying {
            return authorizeReentrantReplacement(in: textView)
        }

        let fileKind = commandProxy?.currentFileKind() ?? .markdown
        let selection = NSRange(affectedCharRange, in: textView.textContentManager)
        if let textView = textView as? MarkdownSTTextView {
            textView.capturePotentialMarkedTextReplacementRange(selection)
        }
        let shouldTriggerCompletion = replacementString.map {
            EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: $0,
                emojiShortcodePrefixBeforeChange: EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(
                    in: textView,
                    selection: selection
                ),
                fileKind: fileKind
            )
        } ?? false
        let proposedBehavior = EditingBehaviorsSupport.proposedChange(
            in: textView,
            affectedRange: affectedCharRange,
            replacementString: replacementString,
            fileKind: fileKind,
            editingGuard: editingBehaviorGuard
        )
        return applyProposedChange(proposedBehavior, to: textView, triggerCompletion: shouldTriggerCompletion)
    }

    private func authorizeReentrantReplacement(in textView: STTextView) -> Bool {
        // EditingBehaviorGuard alone is not writer proof. Only a coordinator path
        // that completed preflight may authorize this re-entrant replacement.
        guard writerAuthorizedTextMutationDepth > 0, writerAuthorizedTextView === textView else {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return false
        }
        isUserEditing = true
        return true
    }

    private func applyProposedChange(
        _ proposedBehavior: EditingBehaviorProposal, to textView: STTextView, triggerCompletion: Bool
    ) -> Bool {
        if case .selectionOnly = proposedBehavior {
            // Skip-over is selection-only. It must not enter the native-source
            // publication state machine or acquire source mutation authority.
            (textView as? MarkdownSTTextView)?
                .discardUnconfirmedMarkedTextReplacementRange()
            return EditingBehaviorsSupport.apply(
                proposedBehavior,
                to: textView,
                editingGuard: editingBehaviorGuard
            )
        }

        if !isUpdating {
            guard preflightTextMutation(
                in: textView,
                allowsPendingStalePublication: true
            ) else {
                (textView as? MarkdownSTTextView)?
                    .discardUnconfirmedMarkedTextReplacementRange()
                return false
            }
            isUserEditing = true
        }

        let shouldAllowNativeInput = applyPreflightedEditingBehavior(
            proposedBehavior,
            to: textView
        )

        if triggerCompletion {
            requestCompletion(afterApplyingChangeIn: textView)
        }

        if !shouldAllowNativeInput {
            (textView as? MarkdownSTTextView)?
                .discardUnconfirmedMarkedTextReplacementRange()
        }
        isNextNativeEditPreflighted = shouldAllowNativeInput && !isUpdating

        return shouldAllowNativeInput
    }

    func textView(
        _ textView: STTextView,
        didChangeTextIn _: NSTextRange,
        replacementString _: String
    ) {
        // A late IME update is removed by textViewDidChangeText immediately
        // after this callback. Keep the installed thumbnail plan and navigation.
        guard !isUpdating, textView.isEditable || !textView.hasMarkedText() else {
            return
        }

        isUserEditing = true
        guard multiRangeUndo == nil else { return }
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
        }
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isUpdating, multiRangeUndo == nil, let textView = notification.object as? STTextView,
              textView.isEditable || !textView.hasMarkedText()
        else {
            return
        }

        if syncTextFromTextViewIfNeeded(textView) {
            isUserEditing = true
            if let textView = textView as? MarkdownSTTextView {
                imageThumbnailPresentationController.documentTextDidChange(in: textView)
            }
        }
        (textView as? MarkdownSTTextView)?
            .clearPotentialMarkedTextReplacementRangeIfUnmarked()
        if let textView = textView as? MarkdownSTTextView {
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
        }
        publishObservedSelection(textView.selectedRange())
        // Scroll sync follows the visible top only. Also reporting the caret line sent the
        // preview two targets per keystroke, and it showed both, one frame apart.
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }
}
