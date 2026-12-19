import AppKit
import MarkdownCore
import STTextView

@MainActor
extension MarkdownTextViewCoordinator {
    func cancelCompletionRequest(in textView: STTextView? = nil) {
        let view = completionRequest?.textView ?? completionAfterEdit
        if completionRequest != nil || completionAfterEdit != nil || proposedCompletion != nil {
            invalidateCompletionItems()
        }
        if let view {
            view.cancelComplete(nil)
        } else if let textView,
                  (textView as? MarkdownSTTextView)?.hasRequestedCompletion ?? textView.isCompletionActive
        {
            textView.cancelComplete(nil)
        }
    }

    func beginCompletionRequest(in textView: STTextView) -> EditorCompletionRequest {
        invalidateCompletionItems()
        let request = EditorCompletionRequest(in: textView)
        completionRequest = request
        return request
    }

    func invalidateCompletionItems() {
        proposedCompletion = nil
        completionAfterEdit = nil
        completionTriggerTask?.cancel()
        completionTriggerTask = nil
        completionRequest = nil
        completionTask?.cancel()
        completionTask = nil
    }

    func completionSource(in textView: STTextView) -> String {
        if textView.textDelegate === self, canProveCurrentInstalledSource(),
           let snapshot = currentInstalledSourceSnapshot
        {
            return snapshot.source
        }
        return MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }

    func textView(
        _ textView: STTextView,
        completionItemsAtLocation _: any NSTextLocation
    ) async -> [any STCompletionItem]? {
        guard !Task.isCancelled else { return nil }
        let view = textView as? MarkdownSTTextView
        let queued = view?.queuedCompletion
        view?.queuedCompletion = nil
        if let queued, completionRequest !== queued { return nil }
        let request = queued ?? beginCompletionRequest(in: textView)
        guard request.matches(textView) else {
            cancelCompletionRequest(in: textView)
            return nil
        }
        let text = completionSource(in: textView)
        let cursor = request.selection.location
        var workspace = completionWorkspace
        workspace.recentlyUsedCompletionIDs = recentCompletionIDs

        let task = Task.detached(priority: .userInitiated) {
            CompletionEngine().complete(text: text, cursor: cursor, workspace: workspace)
        }
        return await resolveCompletionItems(task, for: request)
    }

    func resolveCompletionItems(_ task: Task<[Completion], Never>, for request: EditorCompletionRequest) async
        -> [any STCompletionItem]?
    {
        completionTask = task
        let completions = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard completionRequest === request else { return nil }
        completionTask = nil
        guard !task.isCancelled, !Task.isCancelled, let textView = request.textView,
              request.matches(textView), !completions.isEmpty
        else {
            cancelCompletionRequest()
            return nil
        }
        return completions.map { MarkdownCompletionItem(completion: $0, request: request) }
    }

    func textView(_ textView: STTextView, insertCompletionItem item: any STCompletionItem) {
        guard let item = item as? MarkdownCompletionItem,
              completionRequest === item.request, item.request.matches(textView),
              !editingBehaviorGuard.isApplying else { return }
        cancelCompletionRequest()
        if item.completion.kind == .language {
            let range = item.completion.replacementRange
            guard textView.selectedRange() == NSRange(location: NSMaxRange(range), length: 0),
                  let storage = MarkdownTextView.textStorage(of: textView)?.mutableString,
                  NSMaxRange(range) <= storage.length,
                  storage.substring(with: range) != item.completion.insertText
            else { return }
        }
        guard performPreflightedTextMutation(in: textView, {
            EditorCompletionSupport.insert(
                item.completion,
                into: textView,
                editingGuard: editingBehaviorGuard
            )
        }) else {
            return
        }
        recentCompletionIDs = EditorCompletionSupport.recentCompletionIDs(
            selecting: item.id,
            existing: recentCompletionIDs
        )
    }

    func requestCompletion(afterApplyingChangeIn textView: STTextView) {
        let request = beginCompletionRequest(in: textView)
        completionTriggerTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard let self, completionRequest === request else { return }
            guard !Task.isCancelled, let textView, request.matches(textView) else {
                cancelCompletionRequest()
                return
            }
            completionTriggerTask = nil
            textView.complete(nil)
        }
    }
}
