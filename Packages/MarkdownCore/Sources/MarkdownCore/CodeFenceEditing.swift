import Foundation

enum CodeFenceEditing {
    static func handleEnter(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }

        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        let beforeCursorRange = NSRange(location: line.range.location, length: selection.location - line.range.location)
        let afterCursorRange = NSRange(location: selection.location, length: line.endLocation - selection.location)
        let beforeCursor = MarkdownTextEditingSupport.substring(beforeCursorRange, in: text)
        let afterCursor = MarkdownTextEditingSupport.substring(afterCursorRange, in: text)
        let indentLength = MarkdownTextEditingSupport.leadingWhitespaceLength(in: line.text)
        let indentRange = NSRange(location: 0, length: indentLength)
        let indent = (line.text as NSString).substring(with: indentRange)

        // ``` alone or with an info string, such as the language the completion list just
        // put there. A backtick after the marker makes it inline code (or a longer
        // marker), not this helper's fence.
        let opener = MarkdownTextEditingSupport.trimSpaces(beforeCursor)
        guard opener.hasPrefix("```"),
              !opener.dropFirst(3).contains("`"),
              MarkdownTextEditingSupport.isBlank(afterCursor),
              // Inside any open fence this line is code or a closing fence, never a new
              // block, and the opening line of a block that is already closed needs no
              // second closing fence. Any indentation counts so list-item fences close.
              MarkdownFenceScanner.openingFenceNeedsClosing(
                  in: text,
                  lineStart: line.range.location,
                  indentation: .anyWhitespace
              )
        else {
            return nil
        }

        let newline = MarkdownTextEditingSupport.insertedLineTerminator(on: line, in: text)
        let replacement = "\(newline)\(indent)\(newline)\(indent)```"
        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: replacement,
            selection: NSRange(
                location: selection.location
                    + MarkdownTextEditingSupport.utf16Length(newline)
                    + MarkdownTextEditingSupport.utf16Length(indent),
                length: 0
            )
        )
    }
}
