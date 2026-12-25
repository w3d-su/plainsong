import Foundation

private typealias Edit = MarkdownTextEditingSupport

enum FormattingEditing {
    static func apply(
        _ command: MarkdownFormattingCommand, to text: String, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        if let delimiter = inlineDelimiter(for: command) {
            return toggleDelimiter(delimiter, in: text, selection: selection)
        }
        switch command {
        case .link: return toggleLink(in: text, selection: selection)
        case let .heading(level): return toggleHeading(level: level, in: text, selection: selection)
        case .paragraph: return stripHeading(in: text, selection: selection)
        case .quote: return toggleQuote(in: text, selection: selection)
        case .codeFence: return toggleCodeFence(in: text, selection: selection)
        case .insertInlineMath: return MathEditing.insertInlineMath(in: text, selection: selection, fileKind: fileKind)
        case .insertDisplayMath: return MathEditing.insertDisplayMath(
                in: text,
                selection: selection,
                fileKind: fileKind
            )
        default: return nil
        }
    }

    private static func inlineDelimiter(for command: MarkdownFormattingCommand) -> String? {
        switch command {
        case .bold: "**"
        case .italic: "*"
        case .strikethrough: "~~"
        case .inlineCode: "`"
        default: nil
        }
    }

    private static func toggleDelimiter(_ delimiter: String, in text: String,
                                        selection: NSRange) -> MarkdownEditResult?
    {
        let delimLen = Edit.utf16Length(delimiter)
        if selection.length == 0 {
            return Edit.replacement(
                range: selection, string: delimiter + delimiter,
                selection: NSRange(location: selection.location + delimLen, length: 0)
            )
        }
        let storage = text as NSString
        let selected = storage.substring(with: selection)

        if selection.length >= delimLen * 2, selected.hasPrefix(delimiter), selected.hasSuffix(delimiter) {
            let isBoldNotItalic = delimiter == "*" && selected.hasPrefix("**") && selected.hasSuffix("**")
                && !(selected.hasPrefix("***") && selected.hasSuffix("***"))
            let innerRange = NSRange(location: selection.location + delimLen, length: selection.length - delimLen * 2)
            let inner = storage.substring(with: innerRange)
            if !isBoldNotItalic, !inner.contains(delimiter) {
                return Edit.replacement(
                    range: selection, string: inner,
                    selection: NSRange(location: selection.location, length: innerRange.length)
                )
            }
        }

        let before = selection.location - delimLen
        let after = NSMaxRange(selection)
        let hasOuter = before >= 0
            && Edit.hasString(delimiter, at: before, in: storage)
            && Edit.hasString(delimiter, at: after, in: storage)
        if hasOuter {
            let outerIsBoldOnly = delimiter == "*"
                && before > 0 && Edit.hasString("*", at: before - 1, in: storage)
                && Edit.hasString("*", at: after + 1, in: storage)
                && !(before > 1 && Edit.hasString("*", at: before - 2, in: storage)
                    && Edit.hasString("*", at: after + 2, in: storage))
            if !outerIsBoldOnly, !selected.contains(delimiter) {
                return Edit.replacement(
                    range: NSRange(location: before, length: selection.length + delimLen * 2),
                    string: selected,
                    selection: NSRange(location: before, length: selection.length)
                )
            }
        }

        return Edit.replacement(
            range: selection, string: delimiter + selected + delimiter,
            selection: NSRange(location: selection.location + delimLen, length: selection.length)
        )
    }

    private static func toggleLink(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length > 0 else {
            return Edit.replacement(
                range: selection, string: "[]()", selection: NSRange(location: selection.location + 1, length: 0)
            )
        }
        let selected = Edit.substring(selection, in: text)
        if let label = MarkdownLinkSelection.label(in: selected) {
            return Edit.replacement(
                range: selection, string: label,
                selection: NSRange(location: selection.location, length: Edit.utf16Length(label))
            )
        }
        let replacement = "[\(selected)]()"
        return Edit.replacement(
            range: selection, string: replacement,
            selection: NSRange(location: selection.location + Edit.utf16Length("[\(selected)]("), length: 0)
        )
    }

    private static func toggleHeading(level: Int, in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard (1 ... 6).contains(level) else { return nil }
        let lines = Edit.lines(overlapping: selection, in: text)
        guard !lines.isEmpty else { return nil }
        let desired = String(repeating: "#", count: level) + " "
        if lines.count == 1 {
            let line = lines[0]
            let existing = headingPrefix(in: line.text)
            let prefix = existing?.level == level ? "" : desired
            let offset = existing?.range.location ?? Edit.leadingWhitespaceLength(in: line.text)
            let range = NSRange(location: line.range.location + offset, length: existing?.range.length ?? 0)
            return Edit.replacement(
                range: range, string: prefix,
                selection: mapped(selection, replacing: range, withLength: Edit.utf16Length(prefix))
            )
        }
        guard let replacementRange = Edit.replacementRange(covering: lines) else { return nil }
        let allAtLevel = lines.allSatisfy { headingPrefix(in: $0.text)?.level == level || Edit.isBlank($0.text) }
        let transformed = Edit.joinedLineText(lines, in: text) { line in
            guard !Edit.isBlank(line.text) else { return line.text }
            let storage = line.text as NSString
            if let existing = headingPrefix(in: line.text) {
                let prefix = allAtLevel ? "" : desired
                return storage.substring(to: existing.range.location) + prefix
                    + storage.substring(from: NSMaxRange(existing.range))
            }
            let indent = Edit.leadingWhitespaceLength(in: line.text)
            return storage.substring(to: indent) + desired + storage.substring(from: indent)
        }
        return Edit.replacement(
            range: replacementRange, string: transformed,
            selection: NSRange(location: replacementRange.location, length: Edit.utf16Length(transformed))
        )
    }

    private static func stripHeading(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = Edit.lines(overlapping: selection, in: text)
        if lines.count == 1 {
            let line = lines[0]
            guard let existing = headingPrefix(in: line.text) else { return nil }
            let range = NSRange(location: line.range.location + existing.range.location, length: existing.range.length)
            return Edit.replacement(
                range: range, string: "", selection: mapped(selection, replacing: range, withLength: 0)
            )
        }
        guard let replacementRange = Edit.replacementRange(covering: lines) else { return nil }
        var changed = false
        let transformed = Edit.joinedLineText(lines, in: text) { line in
            guard let existing = headingPrefix(in: line.text) else { return line.text }
            changed = true
            let storage = line.text as NSString
            return storage.substring(to: existing.range.location) + storage.substring(from: NSMaxRange(existing.range))
        }
        guard changed else { return nil }
        return Edit.replacement(
            range: replacementRange, string: transformed,
            selection: NSRange(location: replacementRange.location, length: Edit.utf16Length(transformed))
        )
    }

    private static func toggleQuote(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = Edit.lines(overlapping: selection, in: text)
        guard let replacementRange = Edit.replacementRange(covering: lines) else { return nil }
        let allQuoted = lines.allSatisfy { quotePrefixRange(in: $0.text) != nil || Edit.isBlank($0.text) }
        let transformed = Edit.joinedLineText(lines, in: text) { line in
            if allQuoted {
                guard let quoteRange = quotePrefixRange(in: line.text) else { return line.text }
                let storage = line.text as NSString
                return storage.substring(to: quoteRange.location) + storage.substring(from: NSMaxRange(quoteRange))
            }
            return Edit.isBlank(line.text) ? line.text : "> \(line.text)"
        }
        guard Edit.substring(replacementRange, in: text) != transformed else { return nil }
        let newLength = Edit.utf16Length(transformed)
        let newSelection = selection.length == 0
            ? NSRange(
                location: max(replacementRange.location, selection.location + newLength - replacementRange.length),
                length: 0
            )
            : NSRange(location: replacementRange.location, length: newLength)
        return Edit.replacement(range: replacementRange, string: transformed, selection: newSelection)
    }

    private static func toggleCodeFence(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let line = Edit.line(containing: selection.location, in: text)
        let newline = Edit.insertedLineTerminator(on: line, in: text)
        let nlLen = Edit.utf16Length(newline)
        if selection.length > 0 {
            let selected = Edit.substring(selection, in: text)
            for term in [newline, "\r\n", "\n", "\r"] {
                let openLen = 3 + Edit.utf16Length(term)
                if selection.length >= openLen * 2, selected.hasPrefix("```\(term)"), selected.hasSuffix("\(term)```") {
                    let innerRange = NSRange(
                        location: selection.location + openLen,
                        length: selection.length - openLen * 2
                    )
                    return Edit.replacement(
                        range: selection, string: Edit.substring(innerRange, in: text),
                        selection: NSRange(location: selection.location, length: innerRange.length)
                    )
                }
            }
            return Edit.replacement(
                range: selection, string: "```\(newline)\(selected)\(newline)```",
                selection: NSRange(location: selection.location + 3 + nlLen, length: selection.length)
            )
        }
        return Edit.replacement(
            range: selection, string: "```\(newline)\(newline)```",
            selection: NSRange(location: selection.location + 3 + nlLen, length: 0)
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
        guard (1 ... 6).contains(level), index < storage.length,
              storage.character(at: index) == 32 || storage.character(at: index) == 9
        else { return nil }
        return (level, NSRange(location: hashStart, length: level + 1))
    }

    private static func quotePrefixRange(in line: String) -> NSRange? {
        let storage = line as NSString
        var index = 0
        while index < storage.length, storage.character(at: index) == 32 || storage.character(at: index) == 9 {
            index += 1
        }
        guard index < storage.length, storage.character(at: index) == 62 else { return nil }
        let hasSpace = index + 1 < storage.length && storage.character(at: index + 1) == 32
        return NSRange(location: index, length: hasSpace ? 2 : 1)
    }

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
