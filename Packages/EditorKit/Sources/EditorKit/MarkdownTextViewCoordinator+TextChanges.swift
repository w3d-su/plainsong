import AppKit
import MarkdownCore
import STTextView

extension MarkdownTextViewCoordinator {
    func textViewWillChangeText(_ notification: Notification) {
        if completionAfterEdit == nil || isUpdating || completionAfterEdit !== notification.object as? STTextView
            || completionAfterEdit?.hasMarkedText() == true
        {
            cancelCompletionRequest()
        }
        guard !isUpdating else {
            return
        }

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

        isUserEditing = true
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
        }
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
        if completionAfterEdit === textView, !editingBehaviorGuard.isApplying {
            requestCompletion(afterApplyingChangeIn: textView)
        }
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
        if !isUpdating, editingBehaviorGuard.isApplying {
            return authorizeReentrantReplacement(in: textView)
        }

        let fileKind = commandProxy?.currentFileKind() ?? .markdown
        let selection = NSRange(affectedCharRange, in: textView.textContentManager)
        if let textView = textView as? MarkdownSTTextView {
            textView.capturePotentialMarkedTextReplacementRange(selection)
        }
        let shouldTriggerCompletion = replacementString.map {
            if let request = completionRequest, request.matches(textView),
               completionTriggerTask != nil || completionTask != nil || textView.isCompletionActive
            {
                return request.continuesFiltering($0, replacing: selection)
            }
            return EditorCompletionSupport.shouldTriggerCompletion(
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
            cancelCompletionRequest()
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
                cancelCompletionRequest()
                (textView as? MarkdownSTTextView)?
                    .discardUnconfirmedMarkedTextReplacementRange()
                return false
            }
            isUserEditing = true
        }

        if triggerCompletion, !isUpdating {
            invalidateCompletionItems()
            completionAfterEdit = textView
        } else if completionAfterEdit != nil {
            cancelCompletionRequest()
        }
        let shouldAllowNativeInput = applyPreflightedEditingBehavior(
            proposedBehavior,
            to: textView
        )

        if !shouldAllowNativeInput {
            if completionAfterEdit === textView {
                requestCompletion(afterApplyingChangeIn: textView)
            }
            (textView as? MarkdownSTTextView)?
                .discardUnconfirmedMarkedTextReplacementRange()
        }

        return shouldAllowNativeInput
    }

    func textView(
        _ textView: STTextView,
        didChangeTextIn _: NSTextRange,
        replacementString _: String
    ) {
        guard !isUpdating else {
            return
        }

        isUserEditing = true
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
        }
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let textView = notification.object as? STTextView else { return }
        if completionRequest?.matches(textView) == false {
            cancelCompletionRequest()
        }
        guard !isUpdating else { return }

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
        scrollProxy?.emitVisibleLine(containingUTF16Offset: textView.selectedRange().location, in: textView)
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }
}
