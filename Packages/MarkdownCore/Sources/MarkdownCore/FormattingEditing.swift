import Foundation

enum FormattingEditing {
    static func apply(
        _ command: MarkdownFormattingCommand,
        to text: String,
        selection: NSRange,
        fileKind: FileKind
    ) -> MarkdownEditResult? {
        switch command {
        case .bold:
            toggleDelimiter("**", in: text, selection: selection)
        case .italic:
            toggleDelimiter("*", in: text, selection: selection)
        case .strikethrough:
            toggleDelimiter("~~", in: text, selection: selection)
        case .inlineCode:
            toggleDelimiter("`", in: text, selection: selection)
        case .link:
            toggleLink(in: text, selection: selection)
        case let .heading(level):
            toggleHeading(level: level, in: text, selection: selection)
        case .paragraph:
            stripHeading(in: text, selection: selection)
        case .quote:
            toggleQuote(in: text, selection: selection)
        case .codeFence:
            toggleCodeFence(in: text, selection: selection)
        case .insertInlineMath:
            MathEditing.insertInlineMath(in: text, selection: selection, fileKind: fileKind)
        case .insertDisplayMath:
            MathEditing.insertDisplayMath(in: text, selection: selection, fileKind: fileKind)
        }
    }

    private static func toggleDelimiter(
        _ delimiter: String,
        in text: String,
        selection: NSRange
    ) -> MarkdownEditResult? {
        let delimiterLength = MarkdownTextEditingSupport.utf16Length(delimiter)

        if selection.length == 0 {
            let replacement = delimiter + delimiter
            return MarkdownTextEditingSupport.replacement(
                range: selection,
                string: replacement,
                selection: NSRange(location: selection.location + delimiterLength, length: 0)
            )
        }

        if selection.length >= delimiterLength * 2 {
            let selected = MarkdownTextEditingSupport.substring(selection, in: text)
            if selected.hasPrefix(delimiter), selected.hasSuffix(delimiter),
               EmphasisDelimiterRuns.isOwnPair(delimiter, inside: selection, in: text)
            {
                let innerLength = selection.length - delimiterLength * 2
                let innerRange = NSRange(location: selection.location + delimiterLength, length: innerLength)
                let inner = MarkdownTextEditingSupport.substring(innerRange, in: text)
                return MarkdownTextEditingSupport.replacement(
                    range: selection,
                    string: inner,
                    selection: NSRange(location: selection.location, length: innerLength)
                )
            }
        }

        let beforeLocation = selection.location - delimiterLength
        let afterLocation = selection.location + selection.length
        let hasOuterDelimiters = beforeLocation >= 0 &&
            MarkdownTextEditingSupport.hasString(delimiter, at: beforeLocation, in: text) &&
            MarkdownTextEditingSupport.hasString(delimiter, at: afterLocation, in: text) &&
            EmphasisDelimiterRuns.isOwnPair(delimiter, around: selection, in: text)
        if hasOuterDelimiters {
            let selected = MarkdownTextEditingSupport.substring(selection, in: text)
            return MarkdownTextEditingSupport.replacement(
                range: NSRange(location: beforeLocation, length: selection.length + delimiterLength * 2),
                string: selected,
                selection: NSRange(location: beforeLocation, length: selection.length)
            )
        }

        let selected = MarkdownTextEditingSupport.substring(selection, in: text)
        let replacement = delimiter + selected + delimiter
        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: replacement,
            selection: NSRange(location: selection.location + delimiterLength, length: selection.length)
        )
    }

    private static func toggleLink(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length > 0 else {
            return MarkdownTextEditingSupport.replacement(
                range: selection,
                string: "[]()",
                selection: NSRange(location: selection.location + 1, length: 0)
            )
        }

        let selected = MarkdownTextEditingSupport.substring(selection, in: text)
        if let label = MarkdownLinkSelection.label(in: selected) {
            return MarkdownTextEditingSupport.replacement(
                range: selection,
                string: label,
                selection: NSRange(location: selection.location, length: MarkdownTextEditingSupport.utf16Length(label))
            )
        }

        let replacement = "[\(selected)]()"
        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: replacement,
            selection: NSRange(
                location: selection.location + MarkdownTextEditingSupport.utf16Length("[\(selected)]("),
                length: 0
            )
        )
    }

    private static func toggleHeading(level: Int, in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard (1 ... 6).contains(level) else { return nil }
        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        let existing = headingPrefix(in: line.text)
        let desiredPrefix = String(repeating: "#", count: level) + " "
        let replacementPrefix = existing?.level == level ? "" : desiredPrefix
        let replaceRange = NSRange(
            location: line.range
                .location +
                (existing?.range.location ?? MarkdownTextEditingSupport.leadingWhitespaceLength(in: line.text)),
            length: existing?.range.length ?? 0
        )
        return MarkdownTextEditingSupport.replacement(
            range: replaceRange,
            string: replacementPrefix,
            selection: mapped(
                selection,
                replacing: replaceRange,
                withLength: MarkdownTextEditingSupport.utf16Length(replacementPrefix)
            )
        )
    }

    private static func stripHeading(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        guard let existing = headingPrefix(in: line.text) else { return nil }

        let range = NSRange(location: line.range.location + existing.range.location, length: existing.range.length)
        return MarkdownTextEditingSupport.replacement(
            range: range,
            string: "",
            selection: mapped(selection, replacing: range, withLength: 0)
        )
    }

    private static func toggleQuote(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else {
            return nil
        }

        let marker = "> "
        let allQuoted = lines
            .allSatisfy { quotePrefixRange(in: $0.text) != nil || MarkdownTextEditingSupport.isBlank($0.text) }
        let transformed = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { line in
            if allQuoted {
                if let quoteRange = quotePrefixRange(in: line.text) {
                    let storage = line.text as NSString
                    return storage.substring(to: quoteRange.location) +
                        storage.substring(from: quoteRange.location + quoteRange.length)
                }
                return line.text
            }

            if MarkdownTextEditingSupport.isBlank(line.text) {
                return line.text
            }
            return marker + line.text
        }

        let original = MarkdownTextEditingSupport.substring(replacementRange, in: text)
        guard original != transformed else { return nil }

        let newSelection: NSRange
        if selection.length > 0 {
            newSelection = NSRange(location: replacementRange.location, length: transformed.utf16.count)
        } else if let prefix = quotePrefixRange(in: original) {
            let range = NSRange(location: replacementRange.location + prefix.location, length: prefix.length)
            newSelection = mapped(selection, replacing: range, withLength: 0)
        } else {
            newSelection = NSRange(location: selection.location + marker.utf16.count, length: 0)
        }
        return MarkdownTextEditingSupport.replacement(
            range: replacementRange,
            string: transformed,
            selection: newSelection
        )
    }

    private static func toggleCodeFence(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let firstLine = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        // The line's own terminator, so CRLF and CR documents never gain mixed endings.
        let newline = MarkdownTextEditingSupport.insertedLineTerminator(on: firstLine, in: text)
        let opening = "```" + newline
        let closing = newline + "```"
        let selected = MarkdownTextEditingSupport.substring(selection, in: text)
        let openingLength = MarkdownTextEditingSupport.utf16Length(opening)
        let closingLength = MarkdownTextEditingSupport.utf16Length(closing)

        if selection.length >= openingLength + closingLength, selected.hasPrefix(opening), selected.hasSuffix(closing) {
            let innerRange = NSRange(
                location: selection.location + openingLength,
                length: selection.length - openingLength - closingLength
            )
            let inner = MarkdownTextEditingSupport.substring(innerRange, in: text)
            return MarkdownTextEditingSupport.replacement(
                range: selection,
                string: inner,
                selection: NSRange(location: selection.location, length: MarkdownTextEditingSupport.utf16Length(inner))
            )
        }

        // A fence is only a fence on a line of its own. Text before the selection on its
        // line stays on a line above the opening fence and text after it moves below the
        // closing fence. Otherwise backticks after text open nothing, and backticks
        // followed by text open a fence with that text as its info string that never
        // closes, turning the rest of the document into code. A selection that ends with
        // a line break, as a triple-click selection does, already ends its last line, so
        // the closing fence starts the next one. That fence still gets a line break of its
        // own, or a blank line after the selection would become its line break and the
        // document's final line break would vanish.
        let end = NSMaxRange(selection)
        let endLine = MarkdownTextEditingSupport.line(containing: end, in: text)
        // UTF-16, because `hasSuffix("\n")` compares characters and `\r\n` is one.
        let endsWithLineBreak = selected.utf16.last == 10 || selected.utf16.last == 13
        let before = selection.location > firstLine.range.location ? newline : ""
        let after = endsWithLineBreak || end < endLine.endLocation ? newline : ""
        let replacement = before + opening + selected + (endsWithLineBreak ? "```" : closing) + after
        return MarkdownTextEditingSupport.replacement(
            range: selection,
            string: replacement,
            selection: NSRange(
                location: selection.location + MarkdownTextEditingSupport.utf16Length(before) + openingLength,
                length: selection.length
            )
        )
    }

    private static func headingPrefix(in line: String) -> (level: Int, range: NSRange)? {
        let storage = line as NSString
        var index = 0
        var leadingSpaces = 0
        while index < storage.length, storage.character(at: index) == 32, leadingSpaces < 3 {
            index += 1
            leadingSpaces += 1
        }

        let hashStart = index
        while index < storage.length, storage.character(at: index) == 35 {
            index += 1
        }
        let level = index - hashStart
        guard (1 ... 6).contains(level),
              index < storage.length,
              storage.character(at: index) == 32
        else {
            return nil
        }

        return (level, NSRange(location: hashStart, length: level + 1))
    }

    private static func quotePrefixRange(in line: String) -> NSRange? {
        let storage = line as NSString
        var index = 0
        while index < storage.length, storage.character(at: index) == 32 || storage.character(at: index) == 9 {
            index += 1
        }
        guard index < storage.length, storage.character(at: index) == 62 else { return nil }
        let hasFollowingSpace = index + 1 < storage.length && storage.character(at: index + 1) == 32
        let length = hasFollowingSpace ? 2 : 1
        return NSRange(location: index, length: length)
    }

    /// Carries both ends of `selection` across a replacement, so a selection that
    /// covers the replaced prefix shrinks with it instead of running past the text.
    private static func mapped(_ selection: NSRange, replacing range: NSRange, withLength newLength: Int) -> NSRange {
        func map(_ offset: Int) -> Int {
            if offset < range.location { return offset }
            if offset >= NSMaxRange(range) { return offset + newLength - range.length }
            return range.location + newLength
        }
        let start = map(selection.location)
        return NSRange(location: start, length: max(0, map(NSMaxRange(selection)) - start))
    }
}
