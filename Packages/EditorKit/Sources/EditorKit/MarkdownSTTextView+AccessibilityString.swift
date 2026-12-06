import AppKit
import STTextView

extension MarkdownSTTextView {
    /// Returns nil for a range that does not lie inside the document and an empty string for
    /// an empty range inside it, as `NSTextView` does.
    ///
    /// STTextView 2.4.1 reads both accessibility strings through
    /// `attributedSubstring(forProposedRange:actualRange:)`, which computes
    /// `range.location + range.length`. For `{NSNotFound, n > 0}` that addition overflows and
    /// traps, in Release builds too. A location it cannot resolve, such as `{NSNotFound, 0}`
    /// or one past the end, falls back to the document start, so the request returned the
    /// whole document. That method itself stays as it is: input methods call it.
    override func accessibilityString(for range: NSRange) -> String? {
        guard Self.isAccessibilityStringRange(range, inDocumentOfLength: accessibilityStringDocumentLength) else {
            return nil
        }
        guard range.length > 0 else {
            return ""
        }
        return super.accessibilityString(for: range)
    }

    /// Returns nil for a range that does not lie inside the document and for an empty range,
    /// as `NSTextView` does; see `accessibilityString(for:)`.
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard Self.isAccessibilityStringRange(range, inDocumentOfLength: accessibilityStringDocumentLength),
              range.length > 0
        else {
            return nil
        }
        return super.accessibilityAttributedString(for: range)
    }

    /// Whether `range` lies inside a document of `length` UTF-16 units; an empty range at the
    /// end counts. Never computes `NSMaxRange`, which overflows for `{NSNotFound, n > 0}`.
    static func isAccessibilityStringRange(_ range: NSRange, inDocumentOfLength length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }

    private var accessibilityStringDocumentLength: Int {
        if let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage {
            return textStorage.length
        }
        return NSRange(textContentManager.documentRange, in: textContentManager).length
    }
}
