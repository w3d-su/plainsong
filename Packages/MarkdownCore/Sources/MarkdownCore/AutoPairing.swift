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
        let selected = selection.length > 0 ? storage().substring(with: selection) : ""
        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: pair.open + selected + pair.close,
            selection: NSRange(location: selection.location + 1, length: selection.length)
        )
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
