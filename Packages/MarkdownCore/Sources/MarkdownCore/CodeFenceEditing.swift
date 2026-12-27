import Foundation

public struct TypedFenceOpener {
    private var infoRange: NSRange?

    public init() {}

    public func ends(at selection: NSRange) -> Bool {
        guard let infoRange else { return false }
        return selection.length == 0 && NSMaxRange(infoRange) == selection.location
    }

    public mutating func selectionDidChange(to selection: NSRange) {
        if !ends(at: selection) { infoRange = nil }
    }

    public mutating func trackReplacement(
        in range: NSRange,
        with replacement: String,
        storage: @autoclosure () -> NSString?
    ) {
        guard range.location != NSNotFound else {
            infoRange = nil
            return
        }
        if replacement == "`", range.length == 0, range.location >= 2,
           let storage = storage(), range.location <= storage.length,
           storage.character(at: range.location - 1) == 0x60, storage.character(at: range.location - 2) == 0x60
        {
            infoRange = NSRange(location: range.location + 1, length: 0)
        } else if let info = infoRange,
                  range.location >= info.location, NSMaxRange(range) == NSMaxRange(info),
                  !replacement.contains(where: \.isNewline)
        {
            infoRange = NSRange(location: info.location, length: info.length - range.length + replacement.utf16.count)
        } else {
            infoRange = nil
        }
    }
}

enum CodeFenceEditing {
    static func prefixAfterDocumentBOM(_ prefix: String, endingAt cursor: Int) -> String? {
        guard prefix.hasPrefix("\u{FEFF}"), cursor == prefix.utf16.count else { return nil }
        return String(prefix.dropFirst())
    }

    static func handleEnter(in text: String, selection: NSRange, afterTypingFence: Bool) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }

        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        let beforeCursorRange = NSRange(location: line.range.location, length: selection.location - line.range.location)
        let afterCursorRange = NSRange(location: selection.location, length: line.endLocation - selection.location)
        let prefix = MarkdownTextEditingSupport.substring(beforeCursorRange, in: text)
        let beforeCursor = prefixAfterDocumentBOM(prefix, endingAt: selection.location) ?? prefix
        let afterCursor = MarkdownTextEditingSupport.substring(afterCursorRange, in: text)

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
                  indentation: .anyWhitespace,
                  afterTypingFence: afterTypingFence
              )
        else {
            return nil
        }

        let indentLength = MarkdownTextEditingSupport.leadingWhitespaceLength(in: beforeCursor)
        let indent = (beforeCursor as NSString).substring(to: indentLength)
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
