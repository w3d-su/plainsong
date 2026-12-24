import AppKit
import MarkdownCore
import STTextView

@MainActor
extension MarkdownTextViewCoordinator {
    func textViewCompletionViewController(_ textView: STTextView) -> any STCompletionViewControllerProtocol {
        let controller = EditorCompletionViewController()
        controller.editor = textView
        return controller
    }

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
    ) -> [any STCompletionItem]? {
        guard let view = textView as? MarkdownSTTextView, let items = view.completionPresentation?.prepared,
              let row = items.first as? MarkdownCompletionItem,
              completionRequest === row.request, row.request.matches(view) else { return nil }
        view.completionPresentation?.prepared = nil
        return items
    }

    func textView(
        _ textView: STTextView,
        completionItemsAtLocation _: any NSTextLocation
    ) async -> [any STCompletionItem]? {
        guard !Task.isCancelled else { return nil }
        let request = beginCompletionRequest(in: textView)
        guard request.matches(textView) else {
            cancelCompletionRequest(in: textView)
            return nil
        }
        return await lookupCompletionItems(in: textView, for: request)
    }

    private func lookupCompletionItems(in textView: STTextView, for request: EditorCompletionRequest) async
        -> [any STCompletionItem]?
    {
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

    func requestCompletion(in textView: STTextView) {
        if let editor = textView as? MarkdownSTTextView {
            guard editor.window != nil, EditorCompletionRequest.canComplete(in: editor) else {
                cancelCompletionRequest(in: editor)
                return
            }
        }
        let request = beginCompletionRequest(in: textView)
        completionTriggerTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard let self, completionRequest === request else { return }
            guard !Task.isCancelled, let textView, request.matches(textView) else {
                cancelCompletionRequest()
                return
            }
            completionTriggerTask = nil
            guard let editor = textView as? MarkdownSTTextView else {
                textView.complete(nil)
                // A plain STTextView may decline without calling either delegate.
                // An async delegate that runs later begins its own request.
                if completionRequest === request, !textView.isCompletionActive {
                    completionRequest = nil
                }
                return
            }
            guard let items = await lookupCompletionItems(in: editor, for: request) else { return }
            editor.presentCompletion(items, for: request)
        }
    }
}
