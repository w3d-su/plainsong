import AppKit
import STTextView

@MainActor
extension MarkdownTextViewCoordinator {
    /// A replacement App asks for on another view's behalf (a preview checkbox). It takes
    /// the Format command path, writer preflight and undo included, instead of a
    /// whole-source assignment, which resets the layout and every presentation attribute.
    /// The caret lands after the replacement: STTextView scrolls to the selection after
    /// every edit, and an old caret off screen would pull both panes away from the click.
    ///
    /// Returns true only when App's post-write snapshot shows the edit. Anything else
    /// returns false, so App can fall back to replacing the text itself.
    func performTextReplacement(_ request: EditorTextReplacement, in textView: STTextView) -> Bool {
        guard canTakeTextReplacement(request, in: textView),
              let storage = MarkdownTextView.textStorage(of: textView),
              Self.storage(storage, holds: request.expected, at: request.range)
        else {
            return false
        }

        let written = NSRange(
            location: request.range.location,
            length: (request.replacement as NSString).length
        )
        var preWriteRevision: Int?
        let opened = performPreflightedTextMutation(in: textView) {
            guard let snapshot = currentInstalledSourceSnapshot else { return }
            preWriteRevision = snapshot.revision
            // A click is its own undo step, apart from any typing before or after it.
            textView.breakUndoCoalescing()
            // A rejected publication is restored inside the change notification, before
            // STTextView registers the insert's undo group: without the guard that group
            // stays as a no-op step, and App's fallback write would follow it. The native
            // text equals this snapshot (checked above), so no copy of the view is needed.
            EditorReplaceRejectedWriteUndo(
                textView: textView,
                coordinator: self,
                preWriteSource: snapshot.source,
                preWriteRevision: snapshot.revision
            ).guarding {
                EditingBehaviorsSupport.applyReplacement(
                    request.replacement,
                    replacementRange: request.range,
                    newSelection: NSRange(location: NSMaxRange(written), length: 0),
                    to: textView,
                    editingGuard: editingBehaviorGuard
                )
            }
            textView.breakUndoCoalescing()
        }
        // Native insertion can be refused, and a rejected publication restores the old
        // source: the outcome is what the view and App's snapshot show, not the call.
        guard opened,
              Self.storage(storage, holds: request.replacement, at: written),
              let preWriteRevision,
              let observed = currentInstalledSourceSnapshot
        else {
            return false
        }
        return observed.revision > preWriteRevision
    }

    /// The editor takes the edit only for the exact document and revision App read the
    /// range from, and only while nothing else is changing its text: no composition, no
    /// asynchronous insert or unpublished source, no deferred document switch.
    private func canTakeTextReplacement(
        _ request: EditorTextReplacement,
        in textView: STTextView
    ) -> Bool {
        guard textView.isEditable,
              !textView.hasMarkedText(),
              !editingBehaviorGuard.isApplying,
              !hasPendingWriterLease,
              isNativeSourceSynchronized,
              isPreparedDocumentInstalled,
              installedDocument.installedBindingID == request.bindingID,
              let snapshot = currentInstalledSourceSnapshot
        else {
            return false
        }
        return snapshot.revision == request.revision
    }

    /// Exact UTF-16 match of `text` at `range`. Any range that does not fit the storage,
    /// negative or `NSNotFound` included, is a mismatch rather than a range exception.
    static func storage(_ storage: NSTextStorage, holds text: String, at range: NSRange) -> Bool {
        let length = storage.length
        guard range.location >= 0,
              range.length >= 0,
              range.location <= length,
              range.length <= length - range.location,
              range.length == (text as NSString).length
        else {
            return false
        }
        return storage.mutableString.compare(text, options: .literal, range: range) == .orderedSame
    }
}
