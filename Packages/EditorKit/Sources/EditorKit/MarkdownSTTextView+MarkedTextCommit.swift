import AppKit
import STTextView

extension MarkdownSTTextView {
    /// Moves the caret behind a committed composition, but only when the storage holds
    /// exactly that commit. A rejected write, or an editing behavior that wrote something
    /// else (list continuation, auto-pairing, skip-over), has already placed the caret.
    func ensureInsertionPointAfterInsertedText(
        _ string: Any,
        replacing replacedRange: NSRange,
        lengthBeforeInsertion: Int?
    ) {
        guard let insertedLength = Self.utf16Length(ofInsertedText: string),
              let lengthBeforeInsertion,
              let text = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString,
              text.length == lengthBeforeInsertion - replacedRange.length + insertedLength
        else {
            return
        }
        let insertedRange = NSRange(location: replacedRange.location, length: insertedLength)
        let inserted = (string as? NSAttributedString)?.string ?? string as? String
        guard NSMaxRange(insertedRange) <= text.length,
              text.substring(with: insertedRange) == inserted
        else {
            return
        }

        textSelection = NSRange(location: NSMaxRange(insertedRange), length: 0)
    }

    static func utf16Length(ofInsertedText string: Any) -> Int? {
        switch string {
        case let string as String:
            string.utf16.count
        case let attributedString as NSAttributedString:
            attributedString.length
        default:
            nil
        }
    }

    static func discardedReplacementLength(
        currentText: String,
        fullText: String,
        markedRange: NSRange,
        strayReplacements: [String]
    ) -> Int? {
        let current = currentText as NSString
        let original = fullText as NSString
        guard markedRange.location >= 0, NSMaxRange(markedRange) <= original.length else { return nil }
        let lengthWithoutMarkedText = original.length - markedRange.length
        for replacement in [""] + strayReplacements {
            let replacementRange = NSRange(location: markedRange.location, length: replacement.utf16.count)
            guard current.length == lengthWithoutMarkedText + replacementRange.length,
                  NSMaxRange(replacementRange) <= current.length,
                  current.substring(with: replacementRange) == replacement,
                  original.replacingCharacters(in: markedRange, with: replacement) == currentText
            else {
                continue
            }
            return replacementRange.length
        }

        return nil
    }

    static func strayReplacementStrings(forReservedMarkedTextKey event: NSEvent) -> [String] {
        switch event.keyCode {
        case 36, 76:
            ["\n", "\r"]
        case 49:
            [" "]
        default:
            []
        }
    }
}
