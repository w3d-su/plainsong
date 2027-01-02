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
                selection: selection,
                fileKind: fileKind
            ) : nil
        case .paragraph: return editHeadings(level: nil, in: text, selection: selection, fileKind: fileKind)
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
        var holdsSeparateSpans = false
        if selection.length >= dLen * 2, selected.hasPrefix(delim), selected.hasSuffix(delim) {
            let inner = storage.slice(selection.location + dLen, selection.length - dLen * 2)
            holdsSeparateSpans = EmphasisDelimiterRuns.holdsSeparateSpans(delim, in: selected)
            if !holdsSeparateSpans, EmphasisDelimiterRuns.isOwnPair(delim, inside: selection, in: text) {
                return MarkdownEditResult(
                    selection,
                    inner,
                    sel: NSRange(selection.location, selection.length - dLen * 2)
                )
            }
        }
        let before = selection.location - dLen
        if before >= 0, Edit.hasString(delim, at: before, in: storage),
           Edit.hasString(delim, at: NSMaxRange(selection), in: storage),
           EmphasisDelimiterRuns.isOwnPair(
               delim, around: selection, in: text, holdsSeparateSpans: holdsSeparateSpans
           )
        {
            return MarkdownEditResult(before, selection.length + dLen * 2, selected, sel: before, selection.length)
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

    private static func editHeadings(
        level: Int?, in text: String, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        let lines = Edit.lines(overlapping: selection, in: text as NSString)
        let desired = level.map { String(repeating: "#", count: $0) + " " } ?? ""
        if lines.count == 1 {
            let line = lines[0], existing = headingPrefix(in: line.text)
            if level == nil, existing == nil { return nil }
            let prefix = existing?.level == level ? "" : desired
            let offset = existing?.range.location ?? Edit.leadingWhitespaceLength(in: line.text)
            let range = NSRange(line.range.location + offset, existing?.range.length ?? 0)
            let newLen = (prefix as NSString).length
            return MarkdownEditResult(range, prefix, sel: mapped(selection, replacing: range, withLength: newLen))
        }
        guard let range = Edit.replacementRange(covering: lines) else { return nil }
        // `# install` in a code block or in the frontmatter is a comment, not a heading.
        let units = Array(text.utf16), textStart = MarkdownFenceScanner.frontmatterRange(in: text)?.length ?? 0
        let codeLineEnds = MarkdownParagraphScanner.codeLineEnds(
            in: units, from: max(textStart, units.first == 0xFEFF ? 1 : 0), fileKind: fileKind,
            stopAfterUTF16: NSMaxRange(range)
        )
        // Four columns in, `#` is code, or text of a list item or a footnote where `headingPrefix`
        // would not find the marker again to take it off.
        let isText = { (line: MarkdownLine) -> Bool in
            line.range.location >= textStart && !codeLineEnds.contains(line.endLocation)
                && !isIndentedFourColumns(line.text)
        }
        let stripAll = level == nil || lines.allSatisfy {
            headingPrefix(in: $0.text)?.level == level || Edit.isBlank($0.text) || !isText($0)
        }
        var changed = false
        let transformed = Edit.joinedLineText(lines, in: text) { line in
            guard isText(line) else { return line.text }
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
        guard changed else { return nil }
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
        let original = (text as NSString).substring(with: range)
        guard original != transformed else { return nil }
        var newSel = NSRange(selection.location + 2, 0)
        if selection.length > 0 {
            newSel = NSRange(range.location, (transformed as NSString).length)
        } else if let quote = quotePrefixRange(in: original) {
            newSel = mapped(selection, replacing: NSRange(range.location + quote.location, quote.length), withLength: 0)
        }
        return MarkdownEditResult(range, transformed, sel: newSel)
    }

    private static func toggleCodeFence(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let storage = text as NSString, firstLine = Edit.line(containing: selection.location, in: storage)
        // The line's own terminator, so CRLF and CR documents never gain mixed endings.
        let nl = Edit.insertedLineTerminator(on: firstLine, in: text), nlLen = (nl as NSString).length
        let selected = storage.substring(with: selection)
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
        // A fence is only a fence on a line of its own: text before the selection stays above the opening
        // fence and text after it moves below the closing one, or the fence would never open or close.
        // A selection ending with a line break (triple-click) already ends its last line, so the closing
        // fence starts the next one but keeps a line break of its own, preserving the blank or final line.
        let end = NSMaxRange(selection)
        // UTF-16, because `hasSuffix("\n")` compares characters and `\r\n` is one.
        let endsWithBreak = selected.utf16.last == 10 || selected.utf16.last == 13
        let before = selection.location > firstLine.range.location ? nl : ""
        let after = endsWithBreak || end < Edit.line(containing: end, in: storage).endLocation ? nl : ""
        return MarkdownEditResult(
            selection,
            "\(before)```\(nl)\(selected)\(endsWithBreak ? "" : nl)```\(after)",
            sel: NSRange(selection.location + (before as NSString).length + 3 + nlLen, selection.length)
        )
    }

    /// Carries both ends of `selection` across a replacement, so a selection that covers the
    /// replaced prefix shrinks with it instead of running past the text.
    private static func mapped(_ selection: NSRange, replacing range: NSRange, withLength newLen: Int) -> NSRange {
        func map(_ off: Int) -> Int {
            if off < range.location { return off }
            return off >= NSMaxRange(range) ? off + newLen - range.length : range.location + newLen
        }
        let start = map(selection.location)
        return NSRange(start, max(0, map(NSMaxRange(selection)) - start))
    }

    private static func headingPrefix(in line: String) -> (level: Int, range: NSRange)? {
        let units = Array(line.utf16), hashStart = min(3, units.prefix { $0 == 32 }.count)
        let end: Int = units[hashStart...].firstIndex(where: { $0 != 35 }) ?? units.count
        let level = end - hashStart
        guard (1 ... 6).contains(level), end < units.count, units[end].isSpaceOrTab else { return nil }
        return (level, NSRange(hashStart, level + 1))
    }

    private static func isIndentedFourColumns(_ line: String) -> Bool {
        let indent = line.utf16.prefix(while: \.isSpaceOrTab)
        return indent.count >= 4 || indent.contains(9)
    }

    private static func quotePrefixRange(in line: String) -> NSRange? {
        let units = Array(line.utf16), idx = units.prefix(while: \.isSpaceOrTab).count
        guard idx < units.count, units[idx] == 62 else { return nil }
        return NSRange(idx, idx + 1 < units.count && units[idx + 1] == 32 ? 2 : 1)
    }
}
