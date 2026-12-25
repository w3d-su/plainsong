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

enum EditorLineNumberGutterDigits {
    static let minimum = 3

    static func required(forLineCount lineCount: Int) -> Int {
        max(minimum, String(max(lineCount, 1)).count)
    }

    static func next(forLineCount lineCount: Int, current: Int?) -> Int {
        let required = required(forLineCount: lineCount)
        guard let current, required < current else { return required }
        return lineCount < shrinkThreshold(below: current) ? required : current
    }

    static func shrinkThreshold(below digits: Int) -> Int {
        (0 ..< max(digits - 1, 0)).reduce(1) { acc, _ in acc * 10 } * 9 / 10
    }
}

/// Pure line-number gutter layout mapping visible fragments to numbered labels.
enum EditorLineNumberGutterLayout {
    struct Line: Equatable {
        var frame: CGRect
        var baseline: CGFloat
    }

    struct Fragment: Equatable {
        var location: Int
        var firstLine: Line?
        var bodyFrame: CGRect?
        var extraLine: Line?
    }

    struct Label: Equatable {
        var number: Int
        var baseline: CGFloat
        var frame: CGRect
        var isCurrent: Bool
    }

    static func labels(
        for fragments: [Fragment], lineIndex: EditorScrollLineIndex, selection: NSRange?
    ) -> [Label] {
        let current = currentLineRange(for: selection, in: lineIndex)
        var labels: [Label] = []
        labels.reserveCapacity(fragments.count)
        for fragment in fragments {
            if let first = fragment.firstLine, let number = lineNumber(startingAt: fragment.location, in: lineIndex) {
                labels.append(Label(
                    number: number, baseline: first.baseline,
                    frame: fragment.bodyFrame ?? first.frame, isCurrent: current?.contains(number) == true
                ))
            }
            if let extra = fragment.extraLine,
               let number = lineNumber(startingAt: lineIndex.textUTF16Count, in: lineIndex)
            {
                labels.append(Label(
                    number: number, baseline: extra.baseline,
                    frame: extra.frame, isCurrent: current?.contains(number) == true
                ))
            }
        }
        return labels
    }

    static func lineNumber(startingAt offset: Int, in lineIndex: EditorScrollLineIndex) -> Int? {
        guard offset >= 0, offset <= lineIndex.textUTF16Count else { return nil }
        let line = lineIndex.oneBasedLine(containingUTF16Offset: offset)
        return lineIndex.utf16Offset(forOneBasedLine: line) == offset ? line : nil
    }

    static func currentLineRange(for selection: NSRange?, in lineIndex: EditorScrollLineIndex) -> ClosedRange<Int>? {
        guard let selection, selection.location != NSNotFound, selection.location >= 0 else { return nil }
        let first = lineIndex.oneBasedLine(containingUTF16Offset: selection.location)
        let last = selection.length > 0
            ? lineIndex.oneBasedLine(containingUTF16Offset: NSMaxRange(selection) - 1) : first
        return first ... max(first, last)
    }
}
