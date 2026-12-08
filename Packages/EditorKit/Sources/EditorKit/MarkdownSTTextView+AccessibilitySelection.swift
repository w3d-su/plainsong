import AppKit
import STTextView

extension MarkdownSTTextView {
    /// Ignores a selected-text range that does not lie inside the document, as `NSTextView`
    /// does: AppKit leaves the selection unchanged for `{NSNotFound, 0}`, a location past the
    /// end, or a length that runs past the end. STTextView 2.4.1 calls `assertionFailure()`
    /// when it cannot convert such a range, so an assistive client that set
    /// `AXSelectedTextRange` to `{NSNotFound, 0}` (computer use does this for a click to the
    /// right of the last line) trapped Debug builds; Release builds already returned without
    /// a change.
    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard Self.isAccessibilitySelectionRange(range, inDocumentOfLength: accessibilityDocumentLength) else {
            return
        }
        super.setAccessibilitySelectedTextRange(range)
    }

    /// Whether `range` lies inside a document of `length` UTF-16 units; a caret at the end
    /// counts. Never computes `NSMaxRange`, which overflows for `{NSNotFound, n > 0}`.
    static func isAccessibilitySelectionRange(_ range: NSRange, inDocumentOfLength length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }

    private var accessibilityDocumentLength: Int {
        if let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage {
            return textStorage.length
        }
        return NSRange(textContentManager.documentRange, in: textContentManager).length
    }
}
