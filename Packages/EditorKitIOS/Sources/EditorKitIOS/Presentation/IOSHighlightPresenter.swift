import MarkdownCore
import SyntaxKit
import UIKit

@MainActor
enum IOSHighlightPresenter {
    /// Paints syntax attributes only. Selection, scroll, undo, and typing attributes stay.
    static func apply(
        tokens: [MarkdownSyntaxToken],
        coveredRange: NSRange,
        expectedFragment: String,
        theme: IOSEditorTheme,
        to textView: IOSMarkdownTextView
    ) -> Bool {
        guard textView.markedTextRange == nil else { return false }
        let storage = textView.textStorage
        guard let fragment = IOSTextRanges.substring(storage.string, range: coveredRange),
              ExactSourceText.matches(fragment, expectedFragment)
        else {
            return false
        }

        let selectedRange = textView.selectedRange
        let contentOffset = textView.contentOffset
        let typingAttributes = textView.typingAttributes
        textView.suppressesUndoRegistration = true
        defer {
            textView.suppressesUndoRegistration = false
            if textView.selectedRange != selectedRange {
                textView.selectedRange = selectedRange
            }
            if textView.contentOffset != contentOffset {
                textView.contentOffset = contentOffset
            }
            textView.typingAttributes = typingAttributes
        }

        storage.beginEditing()
        clearOwnedAttributes(in: coveredRange, storage: storage, restoring: theme, on: textView)
        for token in tokens {
            guard token.range.fits(inUTF16Length: Int.max) else { continue }
            let range = NSIntersectionRange(token.range, coveredRange)
            guard range.length > 0 else { continue }
            storage.addAttributes(
                [
                    IOSSyntaxAttribute.key: IOSSyntaxAttribute.token(for: token.kind),
                    .foregroundColor: paintColor(theme.color(for: token.kind), on: textView),
                    .font: theme.font(for: token.kind),
                ],
                range: range
            )
        }
        storage.endEditing()
        return true
    }

    static func clearOwnedAttributes(
        in range: NSRange,
        of textView: IOSMarkdownTextView,
        theme: IOSEditorTheme
    ) {
        guard range.length > 0 else { return }
        textView.suppressesUndoRegistration = true
        textView.textStorage.beginEditing()
        clearOwnedAttributes(in: range, storage: textView.textStorage, restoring: theme, on: textView)
        textView.textStorage.endEditing()
        textView.suppressesUndoRegistration = false
    }

    /// Forced light/dark must not leave a dynamic color for TextKit to resolve
    /// against the host's opposite appearance.
    private static func paintColor(_ color: UIColor, on textView: IOSMarkdownTextView) -> UIColor {
        textView.editor?.resolvedAppearanceColor(color) ?? color
    }

    /// Drops the syntax key only on ranges that currently carry it, and puts
    /// the theme base font and color back on those same ranges. Plain text
    /// outside the owned ranges is left alone.
    private static func clearOwnedAttributes(
        in range: NSRange,
        storage: NSTextStorage,
        restoring theme: IOSEditorTheme,
        on textView: IOSMarkdownTextView
    ) {
        guard range.length > 0, range.fits(inUTF16Length: storage.length) else { return }
        var owned: [NSRange] = []
        storage.enumerateAttribute(IOSSyntaxAttribute.key, in: range) { value, attributeRange, _ in
            guard value != nil else { return }
            owned.append(attributeRange)
        }
        let baseStyle: [NSAttributedString.Key: Any] = [
            .font: theme.baseFont,
            .foregroundColor: paintColor(theme.baseColor, on: textView),
        ]
        for attributeRange in owned {
            storage.removeAttribute(IOSSyntaxAttribute.key, range: attributeRange)
            storage.addAttributes(baseStyle, range: attributeRange)
        }
    }
}
