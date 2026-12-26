import Foundation

private typealias Edit = MarkdownTextEditingSupport

enum FormattingEditing {
    private static let inlineDelimiters: [MarkdownFormattingCommand: String] = [
        .bold: "**", .italic: "*", .strikethrough: "~~", .inlineCode: "`",
    ]

    static func apply(
        _ command: MarkdownFormattingCommand, to text: String, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        if let delim = inlineDelimiters[command] { return toggleDelimiter(delim, in: text, selection: selection) }
        switch command {
        case .link: return toggleLink(in: text, selection: selection)
        case let .heading(level): return (1 ... 6).contains(level) ? editHeadings(
                level: level,
                in: text,
                selection: selection
            ) : nil
        case .paragraph: return editHeadings(level: nil, in: text, selection: selection)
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

    private static func toggleDelimiter(_ delim: String, in text: String, selection: NSRange) -> MarkdownEditResult? {
        let dLen = (delim as NSString).length
        guard selection.length > 0 else {
            return MarkdownEditResult(selection, delim + delim, sel: NSRange(selection.location + dLen, 0))
        }
        let storage = text as NSString, selected = storage.substring(with: selection)
        if selection.length >= dLen * 2, selected.hasPrefix(delim), selected.hasSuffix(delim) {
            let boldOnly = delim == "*" && selected.hasPrefix("**") && selected.hasSuffix("**")
                && !(selected.hasPrefix("***") && selected.hasSuffix("***"))
            let inner = storage.slice(selection.location + dLen, selection.length - dLen * 2)
            if !boldOnly, !inner.contains(delim) {
                return MarkdownEditResult(
                    selection,
                    inner,
                    sel: NSRange(selection.location, selection.length - dLen * 2)
                )
            }
        }
        let before = selection.location - dLen, after = NSMaxRange(selection)
        if before >= 0, Edit.hasString(delim, at: before, in: storage), Edit.hasString(delim, at: after, in: storage) {
            let outerBold = delim == "*" && before > 0
                && Edit.hasString("*", at: before - 1, in: storage) && Edit.hasString("*", at: after + 1, in: storage)
                && !(before > 1 && Edit.hasString("*", at: before - 2, in: storage) && Edit.hasString(
                    "*",
                    at: after + 2,
                    in: storage
                ))
            if !outerBold, !selected.contains(delim) {
                return MarkdownEditResult(before, selection.length + dLen * 2, selected, sel: before, selection.length)
            }
        }
        return MarkdownEditResult(
            selection,
            delim + selected + delim,
            sel: NSRange(selection.location + dLen, selection.length)
        )
    }

    private static func toggleLink(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length > 0 else {
            return MarkdownEditResult(selection, "[]()", sel: NSRange(selection.location + 1, 0))
        }
        let selected = (text as NSString).substring(with: selection)
        if let label = MarkdownLinkSelection.label(in: selected) {
            return MarkdownEditResult(selection, label, sel: NSRange(selection.location, (label as NSString).length))
        }
        return MarkdownEditResult(
            selection,
            "[\(selected)]()",
            sel: NSRange(selection.location + selection.length + 3, 0)
        )
    }

    private static func editHeadings(level: Int?, in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = Edit.lines(overlapping: selection, in: text as NSString)
        let desired = level.map { String(repeating: "#", count: $0) + " " } ?? ""
        if lines.count == 1 {
            let line = lines[0], existing = headingPrefix(in: line.text)
            if level == nil, existing == nil { return nil }
            let prefix = existing?.level == level ? "" : desired
            let offset = existing?.range.location ?? Edit.leadingWhitespaceLength(in: line.text)
            let range = NSRange(line.range.location + offset, existing?.range.length ?? 0)
            let newLen = (prefix as NSString).length
            func map(_ off: Int) -> Int {
                off < range
                    .location ? off : (off >= NSMaxRange(range) ? off + newLen - range.length : range.location + newLen)
            }
            let start = map(selection.location)
            return MarkdownEditResult(range, prefix, sel: NSRange(start, max(0, map(NSMaxRange(selection)) - start)))
        }
        guard let range = Edit.replacementRange(covering: lines) else { return nil }
        let stripAll = level == nil || lines
            .allSatisfy { headingPrefix(in: $0.text)?.level == level || Edit.isBlank($0.text) }
        var changed = false
        let transformed = Edit.joinedLineText(lines, in: text) { line in
            let storage = line.text as NSString
            if let existing = headingPrefix(in: line.text) {
                changed = true
                return storage.substring(to: existing.range.location) + (stripAll ? "" : desired)
                    + storage.substring(from: NSMaxRange(existing.range))
            }
            guard !stripAll, !Edit.isBlank(line.text) else { return line.text }
            changed = true
            let indent = Edit.leadingWhitespaceLength(in: line.text)
            return storage.substring(to: indent) + desired + storage.substring(from: indent)
        }
        guard changed || level != nil else { return nil }
        return MarkdownEditResult(range, transformed, sel: NSRange(range.location, (transformed as NSString).length))
    }

    private static func toggleQuote(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = Edit.lines(overlapping: selection, in: text as NSString)
        guard let range = Edit.replacementRange(covering: lines) else { return nil }
        let allQuoted = lines.allSatisfy { quotePrefixRange(in: $0.text) != nil || Edit.isBlank($0.text) }
        let transformed = Edit.joinedLineText(lines, in: text) { line in
            if allQuoted {
                guard let qr = quotePrefixRange(in: line.text) else { return line.text }
                let storage = line.text as NSString
                return storage.substring(to: qr.location) + storage.substring(from: NSMaxRange(qr))
            }
            return Edit.isBlank(line.text) ? line.text : "> \(line.text)"
        }
        guard (text as NSString).substring(with: range) != transformed else { return nil }
        let newLen = (transformed as NSString).length
        let newSel = selection.length == 0
            ? NSRange(max(range.location, selection.location + newLen - range.length), 0) : NSRange(
                range.location,
                newLen
            )
        return MarkdownEditResult(range, transformed, sel: newSel)
    }

    private static func toggleCodeFence(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let nl = Edit.insertedLineTerminator(on: Edit.line(containing: selection.location, in: text), in: text)
        let nlLen = (nl as NSString).length
        guard selection.length > 0 else {
            return MarkdownEditResult(selection, "```\(nl)\(nl)```", sel: NSRange(selection.location + 3 + nlLen, 0))
        }
        let storage = text as NSString, selected = storage.substring(with: selection)
        for term in [nl, "\r\n", "\n", "\r"] {
            let openLen = 3 + (term as NSString).length
            if selection.length >= openLen * 2, selected.hasPrefix("```\(term)"), selected.hasSuffix("\(term)```") {
                let innerLen = selection.length - openLen * 2
                return MarkdownEditResult(
                    selection,
                    storage.slice(selection.location + openLen, innerLen),
                    sel: NSRange(selection.location, innerLen)
                )
            }
        }
        return MarkdownEditResult(
            selection,
            "```\(nl)\(selected)\(nl)```",
            sel: NSRange(selection.location + 3 + nlLen, selection.length)
        )
    }

    private static func headingPrefix(in line: String) -> (level: Int, range: NSRange)? {
        let units = Array(line.utf16), hashStart = min(3, units.prefix { $0 == 32 }.count)
        let end = units[hashStart...].firstIndex { $0 != 35 } ?? units.count, level = end - hashStart
        guard (1 ... 6).contains(level), end < units.count, units[end].isSpaceOrTab else { return nil }
        return (level, NSRange(hashStart, level + 1))
    }

    private static func quotePrefixRange(in line: String) -> NSRange? {
        let units = Array(line.utf16), idx = units.prefix(while: \.isSpaceOrTab).count
        guard idx < units.count, units[idx] == 62 else { return nil }
        return NSRange(idx, idx + 1 < units.count && units[idx + 1] == 32 ? 2 : 1)
    }
}
