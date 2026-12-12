import Foundation

enum AutoPairing {
    static func handleTyping(
        _ input: String,
        in storage: @autoclosure () -> NSString,
        selection: NSRange,
        fileKind: FileKind
    ) -> MarkdownEditResult? {
        guard MarkdownTextEditingSupport.utf16Length(input) == 1 else { return nil }
        guard input != "*" || selection.length > 0 else { return nil }

        if selection.length == 0, isClosing(input, fileKind: fileKind) {
            let source = storage()
            if selection.location < source.length, source.character(at: selection.location) == input.utf16.first {
                return MarkdownTextEditingSupport.replacement(
                    range: selection, string: "", selection: NSRange(location: selection.location + 1, length: 0)
                )
            }
        }

        guard let pair = pair(for: input, fileKind: fileKind) else { return nil }
        guard !completesBacktickFence(input, in: storage, selection: selection) else { return nil }
        guard !followsWordCharacter(input, in: storage, selection: selection) else { return nil }
        let selected = selection.length > 0 ? storage().substring(with: selection) : ""
        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: pair.open + selected + pair.close,
            selection: NSRange(location: selection.location + 1, length: selection.length)
        )
    }

    /// A backtick typed straight after two others is the third of a code fence, or one more
    /// on a longer fence. Pairing it would leave four, with one after the caret, so the
    /// fence helper on Enter would not see a bare opening fence.
    private static func completesBacktickFence(
        _ input: String,
        in storage: () -> NSString,
        selection: NSRange
    ) -> Bool {
        guard input == "`", selection.length == 0, selection.location >= 2 else { return false }
        let source = storage()
        let backtick = input.utf16.first
        return source.character(at: selection.location - 1) == backtick
            && source.character(at: selection.location - 2) == backtick
    }

    /// `_` straight after a letter, digit or mark is inside a word (`snake_case`), where
    /// CommonMark never lets it open emphasis, and a `"` there is an inch mark or a closing
    /// quote. Pairing either would leave a stray closing character after the caret.
    private static func followsWordCharacter(
        _ input: String,
        in storage: () -> NSString,
        selection: NSRange
    ) -> Bool {
        guard input == "_" || input == "\"", selection.length == 0, selection.location > 0 else { return false }
        let source = storage()
        let previous = source.substring(with: source.rangeOfComposedCharacterSequence(at: selection.location - 1))
        switch previous.unicodeScalars.last?.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber,
             .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        case .connectorPunctuation:
            return input == "_"
        default:
            return false
        }
    }

    private static func pair(for input: String, fileKind: FileKind) -> (open: String, close: String)? {
        switch input {
        case "*":
            ("*", "*")
        case "_":
            ("_", "_")
        case "`":
            ("`", "`")
        case "(":
            ("(", ")")
        case "[":
            ("[", "]")
        case "{":
            ("{", "}")
        case "\"":
            ("\"", "\"")
        case "<" where fileKind == .mdx:
            ("<", ">")
        default:
            nil
        }
    }

    private static func isClosing(_ input: String, fileKind: FileKind) -> Bool {
        switch input {
        case "_", "`", ")", "]", "}", "\"": true
        case ">": fileKind == .mdx
        default: false
        }
    }
}
