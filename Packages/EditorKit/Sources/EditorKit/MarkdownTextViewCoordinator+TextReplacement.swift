import AppKit
import MarkdownCore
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
              !ExactSourceText.matches(request.expected, request.replacement),
              let storage = MarkdownTextView.textStorage(of: textView),
              Self.storage(storage, holds: request.expected, at: request.range)
        else {
            return false
        }

        let written = NSRange(
            location: request.range.location,
            length: (request.replacement as NSString).length
        )
        let previousSelection = textView.selectedRange()
        var preWriteRevision: Int?
        let opened = performPreflightedTextMutation(in: textView) {
            guard canTakeTextReplacement(request, in: textView),
                  let snapshot = currentInstalledSourceSnapshot,
                  MarkdownTextView.textStorage(of: textView) === storage,
                  Self.storage(storage, holds: request.expected, at: request.range)
            else { return }
            preWriteRevision = snapshot.revision
            insertAuthorizedReplacement(
                request.replacement,
                range: request.range,
                preWriteSource: snapshot.source,
                preWriteRevision: snapshot.revision,
                in: textView
            )
        }
        guard opened, let preWriteRevision, installedDocument.installedBindingID == request.bindingID else {
            return false
        }
        // A rejected publication restores the source during insertText. Its proposed
        // caret may now be past the end; only use it for a confirmed write.
        guard let observed = currentInstalledSourceSnapshot,
              observed.revision > preWriteRevision,
              Self.storage(storage, holds: request.replacement, at: written)
        else {
            textView.textSelection = previousSelection.clamped(toLength: storage.length)
            return false
        }
        textView.textSelection = NSRange(location: NSMaxRange(written), length: 0)
        return true
    }

    /// The editor takes the edit only for the exact document and revision App read the
    /// range from, and only while nothing else is changing its text: no composition, no
    /// asynchronous insert or unpublished source, no deferred document switch.
    private func canTakeTextReplacement(
        _ request: EditorTextReplacement,
        in textView: STTextView
    ) -> Bool {
        guard textView.isEditable,
              (textView as? MarkdownSTTextView)?.wysiwygZeroWidthContentStorageDelegate == nil,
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
