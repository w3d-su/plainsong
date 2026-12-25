import AppKit
import STTextView

/// Shared incremental source-line index for scroll sync and the line-number gutter.
///
/// Driven by `NSTextStorage.didProcessEditingNotification` using `mutableString` directly
/// (zero String bridging), so every character mutation — including direct storage writes or
/// same-length newline replacements that bypass `STTextViewDelegate` — keeps line numbers
/// and scroll sync exact in O(edit).
@MainActor
final class EditorLineIndexCache {
    private weak var textView: STTextView?
    private var index: EditorScrollLineIndex?
    private var storageObserver: NotificationToken?
    private var fallbackObserver: NotificationToken?
    var textDidChangeHandler: (() -> Void)?
    private(set) var rebuildCount = 0

    init(textView: STTextView) {
        self.textView = textView
        if let storage = MarkdownTextView.textStorage(of: textView) {
            storageObserver = NotificationToken(NotificationCenter.default.addObserver(
                forName: NSTextStorage.didProcessEditingNotification,
                object: storage,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          let textView = self.textView,
                          let liveStorage = MarkdownTextView.textStorage(of: textView),
                          liveStorage.editedMask.contains(.editedCharacters)
                    else { return }
                    self.storageDidEditCharacters(
                        in: liveStorage,
                        editedRange: liveStorage.editedRange,
                        changeInLength: liveStorage.changeInLength
                    )
                }
            })
        }
        fallbackObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification,
            object: textView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.storageObserver == nil { self.index = nil }
                self.textDidChangeHandler?()
            }
        })
    }

    static func cache(for textView: STTextView) -> EditorLineIndexCache {
        (textView as? MarkdownSTTextView)?.lineIndexCache ?? EditorLineIndexCache(textView: textView)
    }

    /// Kept for callers/tests forwarding `STTextViewDelegate.willChangeTextIn`; the storage
    /// observer already handles every character edit authoritatively when storage is present.
    func textWillChange(in range: NSRange, replacementString: String) {
        guard storageObserver == nil, var current = index else { return }
        index = nil
        if current.replaceCharacters(in: range, with: replacementString) {
            index = current
        }
    }

    func currentIndex() -> EditorScrollLineIndex {
        let text: NSString = textView.map {
            MarkdownTextView.textStorage(of: $0)?.mutableString ?? ($0.text ?? "") as NSString
        } ?? ""
        if let index, index.textUTF16Count == text.length { return index }
        let rebuilt = EditorScrollLineIndex(utf16: text)
        rebuildCount += 1
        index = rebuilt
        return rebuilt
    }

    private func storageDidEditCharacters(
        in storage: NSTextStorage,
        editedRange: NSRange,
        changeInLength: Int
    ) {
        guard var current = index else { return }
        index = nil
        let previousLength = editedRange.length - changeInLength
        let source = storage.mutableString
        guard editedRange.location != NSNotFound,
              previousLength >= 0,
              NSMaxRange(editedRange) <= source.length
        else { return }
        let replacement = source.substring(with: editedRange)
        if current.replaceCharacters(
            in: NSRange(location: editedRange.location, length: previousLength),
            with: replacement
        ), current.textUTF16Count == source.length {
            index = current
        }
    }
}
