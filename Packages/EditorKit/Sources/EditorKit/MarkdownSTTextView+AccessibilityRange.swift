import AppKit
import STTextView

/// The bounds check shared by the accessibility overrides that take an `NSRange` from an
/// assistive client: `setAccessibilitySelectedTextRange(_:)`, `accessibilityString(for:)` and
/// `accessibilityAttributedString(for:)`.
extension MarkdownSTTextView {
    /// Whether `range` lies inside a document of `length` UTF-16 units; an empty range at the
    /// end (a caret after the last character) counts. Never computes `NSMaxRange`, which
    /// overflows for `{NSNotFound, n > 0}`.
    static func isAccessibilityRange(_ range: NSRange, inDocumentOfLength length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }

    /// The document's length in UTF-16 units, the unit accessibility ranges count in.
    var accessibilityDocumentLength: Int {
        if let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage {
            return textStorage.length
        }
        return NSRange(textContentManager.documentRange, in: textContentManager).length
    }
}
