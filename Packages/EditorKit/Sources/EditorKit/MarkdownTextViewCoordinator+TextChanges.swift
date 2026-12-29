import AppKit
import MarkdownCore
import STTextView

struct ProposedCompletionEdit {
    weak var textView: STTextView?
    weak var range: NSTextRange?
    let replacement: String
}

extension MarkdownTextViewCoordinator {
    func textViewWillChangeText(_ notification: Notification) {
        let textView = notification.object as? STTextView
        let applyingPair = editingBehaviorGuard.isApplying && completionAfterEdit === textView
        if isUpdating || (proposedCompletion == nil && !applyingPair) {
            cancelCompletionRequest(in: textView)
        }
        guard !isUpdating else { return }

        if let textView {
            (textView as? MarkdownSTTextView)?.inputUndo.resumeRegistration()
            acquireWriterForDirectEdit(in: textView)
        }
        isChangingNativeText = true
        if let textView = textView as? MarkdownSTTextView {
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
        if completionAfterEdit === textView, !editingBehaviorGuard.isApplying {
            requestCompletion(in: textView)
        }
    }

    func textView(
        _ textView: STTextView,
        willChangeTextIn affectedCharRange: NSTextRange,
        replacementString: String
    ) {
        if let proposal = proposedCompletion {
            if proposal.textView === textView, proposal.range === affectedCharRange,
               proposal.replacement == replacementString, !textView.hasMarkedText()
            {
                invalidateCompletionItems()
                completionAfterEdit = textView
            } else {
                cancelCompletionRequest(in: textView)
            }
        }
        guard let textView = textView as? MarkdownSTTextView else {
            return
        }
        // Every replacement, including programmatic updates, keeps the shared line index
        // (scroll sync, line numbers) in step without rescanning the document.
        let range = NSRange(affectedCharRange, in: textView.textContentManager)
        textView.lineIndexCache.textWillChange(in: range, replacementString: replacementString)
        guard !isUpdating else {
            textView.typedFenceOpener = TypedFenceOpener()
            return
        }
        textView.typedFenceOpener.trackReplacement(
            in: range, with: replacementString, storage: MarkdownTextView.textStorage(of: textView)?.mutableString
        )
        textView.confirmPotentialMarkedTextReplacementRange(range)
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

        proposedCompletion = nil
        let fileKind = commandProxy?.currentFileKind() ?? .markdown
        let selection = NSRange(affectedCharRange, in: textView.textContentManager)
        if let textView = textView as? MarkdownSTTextView {
            textView.capturePotentialMarkedTextReplacementRange(selection)
        }
        let shouldTriggerCompletion = replacementString.map {
            if let request = completionRequest, request.selection == selection,
               $0.count == 1, !$0.contains(where: \.isWhitespace), request.matches(textView),
               completionTriggerTask?.isCancelled == false || completionTask?.isCancelled == false ||
               textView.isCompletionActive
            {
                return EditorCompletionSupport.continuesCompletion(
                    with: $0, kind: (textView as? MarkdownSTTextView)?.completionPresentation?.kind
                )
            }
            return EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: $0,
                emojiShortcodePrefixBeforeChange: EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(
                    in: textView,
                    selection: selection
                ),
                linePrefixBeforeChange: EditorCompletionSupport.linePrefixBeforeSelection(
                    in: textView,
                    selection: selection,
                    requiringFence: true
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
        let allowNativeInput = applyProposedChange(
            proposedBehavior, to: textView, triggerCompletion: shouldTriggerCompletion
        )
        if allowNativeInput, shouldTriggerCompletion, !isUpdating, let replacementString {
            proposedCompletion = ProposedCompletionEdit(
                textView: textView, range: affectedCharRange, replacement: replacementString
            )
        }
        return allowNativeInput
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
            cancelCompletionRequest(in: textView)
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

        if triggerCompletion, !isUpdating, case .textMutation = proposedBehavior {
            invalidateCompletionItems()
            completionAfterEdit = textView
        }
        let shouldAllowNativeInput = applyPreflightedEditingBehavior(
            proposedBehavior,
            to: textView
        )

        if !shouldAllowNativeInput {
            if completionAfterEdit === textView {
                requestCompletion(in: textView)
            }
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
        guard let textView = notification.object as? STTextView else { return }
        if completionAfterEdit == nil, completionRequest?.matches(textView) != true {
            cancelCompletionRequest(in: textView)
        }
        guard !isUpdating, multiRangeUndo == nil, textView.isEditable || !textView.hasMarkedText() else {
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
            textView.typedFenceOpener.selectionDidChange(to: textView.selectedRange())
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
        }
        publishObservedSelection(textView.selectedRange())
        // Scroll sync follows the visible top only. Also reporting the caret line sent the
        // preview two targets per keystroke, and it showed both, one frame apart.
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }
}
