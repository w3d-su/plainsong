import Foundation

/// Pure logic for Format ▸ Insert Inline Math / Insert Display Math.
///
/// Where insertion is unsafe is decided by `MathInsertionContext` (a conservative
/// line-level guard that runs only when a command is invoked). An invalid context is a
/// safe no-op (`nil`). Inside an existing formula the command never wraps again; it
/// selects the editable formula content instead (it is not a remove toggle).
enum MathEditing {
    static func insertInlineMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let selection = MarkdownTextEditingSupport.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(in: text, selection: selection, fileKind: fileKind, display: false) {
        case .refused:
            return nil
        case let .existingFormula(inner):
            return selectionOnly(inner, at: selection.location)
        case .allowed:
            break
        }
        // New delimiters must stand alone: an adjacent `$` would merge into a
        // `$$` run, and a preceding backslash escapes the opening `$`.
        guard !touchesDollarOrEscape(selection, in: text) else { return nil }

        guard selection.length > 0 else {
            return MarkdownTextEditingSupport.replacement(
                range: selection,
                string: "$x$",
                selection: NSRange(location: selection.location + 1, length: 1)
            )
        }

        // Inline math stays on one line; multi-line selections are a safe no-op.
        let selected = MarkdownTextEditingSupport.substring(selection, in: text)
        // Math text has no backslash escapes: any `$` inside the selection
        // closes the formula early, and an odd trailing `\` run leaves `$…\$`
        // as a KaTeX error. Refuse rather than write something that is not a formula.
        guard !selected.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x24 }),
              !isEscaped(at: NSMaxRange(selection), in: text as NSString)
        else { return nil }

        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: "$\(selected)$",
            selection: NSRange(location: selection.location + 1, length: selection.length)
        )
    }

    static func insertDisplayMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let selection = MarkdownTextEditingSupport.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(in: text, selection: selection, fileKind: fileKind, display: true) {
        case .refused:
            return nil
        case let .existingFormula(inner):
            return selectionOnly(inner, at: selection.location)
        case .allowed:
            break
        }

        // On a blank line the block replaces the (possibly whitespace-only) line
        // content; anywhere else it inserts at the caret.
        let insertionRange: NSRange
        if selection.length == 0 {
            let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
            insertionRange = MarkdownTextEditingSupport.isBlank(line.text) ? line.range : selection
        } else {
            insertionRange = selection
        }

        let selected = MarkdownTextEditingSupport.substring(selection, in: text)
        let trimmed = selected.trimmingCharacters(in: .newlines)
        let inner = trimmed.isEmpty ? "x" : trimmed
        let storage = text as NSString
        let prefix = paragraphPadding(adjacentTo: insertionRange.location, in: storage, before: true)
        let suffix = paragraphPadding(adjacentTo: NSMaxRange(insertionRange), in: storage, before: false)
        let replacement = "\(prefix)$$\n\(inner)\n$$\(suffix)"
        let innerStart = insertionRange.location + MarkdownTextEditingSupport.utf16Length(prefix) + 3
        return MarkdownTextEditingSupport.replacement(
            range: insertionRange,
            string: replacement,
            selection: NSRange(
                location: innerStart,
                length: MarkdownTextEditingSupport.utf16Length(inner)
            )
        )
    }

    private static func touchesDollarOrEscape(_ range: NSRange, in text: String) -> Bool {
        let storage = text as NSString
        let end = NSMaxRange(range)
        if end < storage.length, storage.character(at: end) == dollar { return true }
        guard range.location > 0 else { return false }
        let previous = storage.character(at: range.location - 1)
        if previous == dollar { return !isEscaped(at: range.location - 1, in: storage) }
        return isEscaped(at: range.location, in: storage)
    }

    /// Odd run of backslashes immediately before `location`.
    private static func isEscaped(at location: Int, in storage: NSString) -> Bool {
        var count = 0
        var index = location
        while index > 0, storage.character(at: index - 1) == backslash {
            count += 1
            index -= 1
        }
        return count % 2 == 1
    }

    private static let dollar: unichar = 0x24
    private static let backslash: unichar = 0x5C

    private static func selectionOnly(_ selection: NSRange, at location: Int) -> MarkdownEditResult {
        MarkdownTextEditingSupport.replacement(
            range: NSRange(location: location, length: 0),
            string: "",
            selection: selection
        )
    }

    /// A $$ block needs a paragraph break on each side. Count the line terminators
    /// already adjacent (CRLF counts once) and supply only the missing ones.
    private static func paragraphPadding(adjacentTo location: Int, in storage: NSString, before: Bool) -> String {
        func unit(_ distance: Int) -> unichar? {
            let index = before ? location - 1 - distance : location + distance
            guard index >= 0, index < storage.length else { return nil }
            return storage.character(at: index)
        }
        guard let adjacent = unit(0) else { return "" }
        guard adjacent == 10 || adjacent == 13 else { return "\n\n" }
        let second = unit(1)
        let isPair = before ? adjacent == 10 && second == 13 : adjacent == 13 && second == 10
        let next = isPair ? unit(2) : second
        return next == 10 || next == 13 ? "" : "\n"
    }
}
