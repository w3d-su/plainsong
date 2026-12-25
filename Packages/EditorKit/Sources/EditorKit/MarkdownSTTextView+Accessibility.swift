import AppKit
import STTextView

/// Bounds-checked accessibility overrides preventing STTextView 2.4.1 crashes on invalid
/// assistive ranges (e.g. `{NSNotFound, n}`), plus raw-Markdown selected text in WYSIWYG mode.
extension MarkdownSTTextView {
    static func isAccessibilityRange(_ range: NSRange, inDocumentOfLength length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }

    var accessibilityDocumentLength: Int {
        if let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage {
            return textStorage.length
        }
        return NSRange(textContentManager.documentRange, in: textContentManager).length
    }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard Self.isAccessibilityRange(range, inDocumentOfLength: accessibilityDocumentLength) else { return }
        super.setAccessibilitySelectedTextRange(range)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        guard Self.isAccessibilityRange(range, inDocumentOfLength: accessibilityDocumentLength) else { return nil }
        return range.length > 0 ? super.accessibilityString(for: range) : ""
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard Self.isAccessibilityRange(range, inDocumentOfLength: accessibilityDocumentLength),
              range.length > 0
        else { return nil }
        return super.accessibilityAttributedString(for: range)
    }

    override func accessibilitySelectedText() -> String? {
        guard wysiwygZeroWidthContentStorageDelegate != nil,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString
        else { return super.accessibilitySelectedText() }
        return textLayoutManager.textSelections
            .flatMap(\.textRanges)
            .filter { !$0.isEmpty }
            .map { NSRange($0, in: textContentManager).clamped(toLength: storage.length) }
            .sorted { $0.location < $1.location }
            .map { storage.substring(with: $0) }
            .joined(separator: "\n")
    }
}
