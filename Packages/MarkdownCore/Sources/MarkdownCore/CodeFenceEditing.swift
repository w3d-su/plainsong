import Foundation

private typealias Edit = MarkdownTextEditingSupport

/// Tracks a code fence opener typed in this session, through its info string.
public struct TypedFenceOpener {
    private var infoRange: NSRange?
    public init() {}

    public func ends(at selection: NSRange) -> Bool {
        infoRange.map { selection.length == 0 && NSMaxRange($0) == selection.location } ?? false
    }

    public mutating func selectionDidChange(to selection: NSRange) {
        if !ends(at: selection) { infoRange = nil }
    }

    public mutating func trackReplacement(
        in range: NSRange, with replacement: String, storage: @autoclosure () -> NSString?
    ) {
        guard range.location != NSNotFound else {
            infoRange = nil
            return
        }
        if replacement == "`", range.length == 0, range.location >= 2,
           let storage = storage(), range.location <= storage.length,
           storage.character(at: range.location - 1) == 0x60, storage.character(at: range.location - 2) == 0x60
        {
            infoRange = NSRange(range.location + 1, 0)
        } else if let info = infoRange, range.location >= info.location, NSMaxRange(range) == NSMaxRange(info),
                  !replacement.contains(where: \.isNewline)
        {
            infoRange = NSRange(info.location, info.length - range.length + replacement.utf16.count)
        } else { infoRange = nil }
    }
}

enum CodeFenceEditing {
    static func prefixAfterDocumentBOM(_ prefix: String, endingAt cursor: Int) -> String? {
        prefix.hasPrefix("\u{FEFF}") && cursor == prefix.utf16.count ? String(prefix.dropFirst()) : nil
    }

    static func handleEnter(in text: String, selection: NSRange, afterTypingFence: Bool) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }
        let storage = text as NSString, line = Edit.line(containing: selection.location, in: storage)
        // Between the halves of a CRLF pair the caret is past the line's text.
        guard selection.location <= line.endLocation else { return nil }
        let prefix = storage.slice(line.range.location, selection.location - line.range.location)
        let before = prefixAfterDocumentBOM(prefix, endingAt: selection.location) ?? prefix
        // ``` alone or with an info string. A backtick after the marker makes it inline code or a
        // longer marker. The opening line of a block that is already closed needs no second closer,
        // and any indentation counts so list-item fences close.
        let opener = before.trimmingCharacters(in: .whitespaces)
        guard opener.hasPrefix("```"), !opener.dropFirst(3).contains("`"),
              Edit.isBlank(storage.slice(selection.location, line.endLocation - selection.location)),
              MarkdownFenceScanner.openingFenceNeedsClosing(
                  in: text, lineStart: line.range.location, indentation: .anyWhitespace,
                  afterTypingFence: afterTypingFence
              ) else { return nil }
        let indent = (before as NSString).substring(to: Edit.leadingWhitespaceLength(in: before))
        let nl = Edit.insertedLineTerminator(on: line, in: text)
        return MarkdownEditResult(
            selection, "\(nl)\(indent)\(nl)\(indent)```",
            sel: NSRange(selection.location + (nl as NSString).length + (indent as NSString).length, 0)
        )
    }
}
