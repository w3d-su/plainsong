import Foundation

/// Plans the Format ▸ Line Breaks source conversions. Pure: it reads the source and
/// returns edits (`docs/decisions/2026-12-06-line-break-conversion-engine.md`).
///
/// Only line breaks between two lines of one paragraph change. Code (fenced, indented),
/// `$$` math, HTML blocks, tables, frontmatter, MDX ESM, JSX and expression blocks,
/// headings (ATX and setext), thematic breaks, link reference and footnote definitions,
/// and a paragraph's last line are never touched; neither is a line break inside inline
/// syntax (`LineBreakConversionSkip.Reason`). Edits keep the source's own line endings
/// (`\n`, `\r\n` or `\r`).
public enum LineBreakConverter {
    public static func convert(
        _ operation: LineBreakConversionOperation,
        in source: String,
        scope: LineBreakConversionScope = .document,
        fileKind: FileKind = .markdown
    ) -> LineBreakConversion {
        let units = Array(source.utf16)
        var planner = LineBreakPlanner(units: units, operation: operation, scope: scope, fileKind: fileKind)
        let paragraphs = MarkdownParagraphScanner.paragraphs(
            in: units,
            from: bodyStart(of: source, units: units),
            fileKind: fileKind
        )
        for paragraph in paragraphs {
            planner.plan(paragraph)
        }
        return LineBreakConversion(operation: operation, edits: planner.edits, skippedLineBreaks: planner.skipped)
    }

    /// Past the leading frontmatter block, else past a byte order mark.
    private static func bodyStart(of source: String, units: [UInt16]) -> Int {
        if let frontmatter = MarkdownFenceScanner.frontmatter(in: source) {
            return NSMaxRange(frontmatter.range)
        }
        return units.first == MarkdownUnit.byteOrderMark ? 1 : 0
    }
}

/// What ends a paragraph line, as CommonMark reads it.
private enum MarkdownLineBreakKind: Equatable {
    case soft
    /// A backslash right before the line ending.
    case backslash
    /// Two or more spaces right before the line ending.
    case spaces
}

private struct LineBreakPlanner {
    let units: [UInt16]
    let operation: LineBreakConversionOperation
    let scope: LineBreakConversionScope
    let fileKind: FileKind
    private(set) var edits: [LineBreakConversionEdit] = []
    private(set) var skipped: [LineBreakConversionSkip] = []

    mutating func plan(_ paragraph: MarkdownParagraph) {
        let candidates = paragraph.lines.indices.dropLast().filter { index in
            isInScope(paragraph.lines[index]) && appliesTo(kind(of: paragraph.lines[index]))
        }
        guard !candidates.isEmpty else { return }
        if paragraph.lines.contains(where: hasAmbiguousLiteralAutolink) {
            skipped.append(contentsOf: candidates.map {
                LineBreakConversionSkip(location: paragraph.lines[$0].end, reason: .inlineSyntax)
            })
            return
        }
        let inline = MarkdownInlineLineEndings(
            paragraph: paragraph,
            units: units,
            fileKind: fileKind,
            findsSpans: operation == .softToParagraphs
        )
        // micromark reads no literal autolink after an unclosed `[` earlier in the
        // paragraph, so a new paragraph before one can turn its text into a link.
        var autolinkFollows = Array(repeating: false, count: paragraph.lines.count)
        if operation == .softToParagraphs {
            for index in paragraph.lines.indices.dropLast().reversed() {
                let next = paragraph.lines[index + 1]
                autolinkFollows[index] = autolinkFollows[index + 1]
                    || containsLiteralAutolink(from: next.contentStart, to: next.end)
            }
        }
        for index in candidates {
            let line = paragraph.lines[index]
            if index == 0, case .listItem = paragraph.containers.last, isStandaloneTaskMarker(line) {
                skip(line, .blockStructure)
                continue
            }
            if inline.isProtected[index] || inline.isInsideSpan[index] || autolinkFollows[index] {
                skip(line, .inlineSyntax)
                continue
            }
            switch operation {
            case .softToHard:
                hardenSoftBreak(after: line, before: paragraph.lines[index + 1])
            case .hardToSoft:
                softenHardBreak(after: line, before: paragraph.lines[index + 1])
            case .softToParagraphs:
                splitParagraph(paragraph, before: paragraph.lines[index + 1], after: line)
            }
        }
    }

    // MARK: - Operations

    private mutating func hardenSoftBreak(after line: MarkdownParagraphLine, before next: MarkdownParagraphLine) {
        if opensDelimiterRun(endingAt: line.end, lineStart: line.contentStart)
            || endsInLiteralAutolink(at: line.end, lineStart: line.contentStart)
            || endsInMDXLessThan(line)
        {
            skip(line, .inlineSyntax)
            return
        }
        if isEmptyListItemMarker(from: line.contentStart, to: line.end)
            || createsTable(header: line, before: next, headerEnd: line.end, appendingBackslash: true)
        {
            // `* ` is paragraph text, as an empty item cannot interrupt a paragraph;
            // `* \` is an item that can.
            skip(line, .blockStructure)
            return
        }
        edits.append(LineBreakConversionEdit(range: NSRange(location: line.end, length: 0), replacement: "\\"))
    }

    private mutating func softenHardBreak(after line: MarkdownParagraphLine, before next: MarkdownParagraphLine) {
        switch kind(of: line) {
        case .soft:
            return
        case .backslash:
            let backslash = line.end - 1
            if opensDelimiterRun(endingAt: backslash, lineStart: line.contentStart)
                || endsInLiteralAutolink(at: backslash, lineStart: line.contentStart)
            {
                skip(line, .inlineSyntax)
                return
            }
            let editStart = softEndingStart(before: backslash, lineStart: line.contentStart)
            if MarkdownParagraphScanner.startsBlockOnItsOwn(
                at: line.contentStart,
                lineEnd: editStart,
                units: units,
                fileKind: fileKind
            ) || createsTable(header: line, before: next, headerEnd: editStart, appendingBackslash: false) {
                skip(line, .blockStructure)
                return
            }
            removeEnding(from: editStart, to: line.end)
        case .spaces:
            removeEnding(from: softEndingStart(before: line.end, lineStart: line.contentStart), to: line.end)
        }
    }

    /// Removing a backslash can expose a second hard break made of spaces.
    /// Keep a single space where an odd run of backslashes would otherwise be exposed.
    private func softEndingStart(before end: Int, lineStart: Int) -> Int {
        guard let start = hardSpacesStart(before: end, lineStart: lineStart) else { return end }
        return start + trailingBackslashCount(endingAt: start, lineStart: lineStart) % 2
    }

    /// A single tab anywhere in the trailing whitespace makes the break soft.
    private func hardSpacesStart(before end: Int, lineStart: Int) -> Int? {
        var start = end
        while start > lineStart, units[start - 1] == MarkdownUnit.space {
            start -= 1
        }
        guard end - start >= 2, start == lineStart || units[start - 1] != MarkdownUnit.tab else { return nil }
        return start
    }

    private mutating func removeEnding(from start: Int, to end: Int) {
        edits.append(LineBreakConversionEdit(range: NSRange(location: start, length: end - start), replacement: ""))
    }

    private func createsTable(
        header: MarkdownParagraphLine,
        before next: MarkdownParagraphLine,
        headerEnd: Int,
        appendingBackslash: Bool
    ) -> Bool {
        let scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind)
        guard scanner.looksLikeDelimiterRow(from: next.contentStart, to: next.end) else { return false }
        guard let cells = scanner.delimiterRowCellCount(from: next.contentStart, to: next.end) else { return true }
        return scanner.tableRowCellCount(
            from: header.contentStart, to: headerEnd, appendingBackslash: appendingBackslash
        ) == cells
    }

    /// A blank line with the paragraph's block quote markers, then the next line with
    /// every container's prefix when its own no longer works: a lazy line, or one
    /// indented four or more columns (indented code once it starts a paragraph).
    private mutating func splitParagraph(
        _ paragraph: MarkdownParagraph,
        before next: MarkdownParagraphLine,
        after line: MarkdownParagraphLine
    ) {
        if endsInMDXLessThan(line) || endsInLiteralAutolink(at: line.end, lineStart: line.contentStart) {
            skip(line, .inlineSyntax)
            return
        }
        guard !MarkdownParagraphScanner.startsBlockAfterBlankLine(
            at: next.contentStart,
            lineEnd: next.end,
            units: units,
            fileKind: fileKind
        ) else {
            skip(line, .blockStructure)
            return
        }
        let terminator = String(decoding: units[line.end ..< line.terminatorEnd], as: UTF16.self)
        let blankLine = paragraph.blankLinePrefix + terminator
        if next.keepsPrefix {
            edits.append(LineBreakConversionEdit(
                range: NSRange(location: next.start, length: 0),
                replacement: blankLine
            ))
        } else {
            edits.append(LineBreakConversionEdit(
                range: NSRange(location: next.start, length: next.contentStart - next.start),
                replacement: blankLine + paragraph.continuationPrefix
            ))
        }
    }
}

// MARK: - Line break and syntax checks

extension LineBreakPlanner {
    private func kind(of line: MarkdownParagraphLine) -> MarkdownLineBreakKind {
        if hardSpacesStart(before: line.end, lineStart: line.contentStart) != nil {
            return .spaces
        }
        if trailingBackslashCount(endingAt: line.end, lineStart: line.contentStart) % 2 == 1 {
            return .backslash
        }
        return .soft
    }

    private func appliesTo(_ kind: MarkdownLineBreakKind) -> Bool {
        switch operation {
        case .softToHard, .softToParagraphs:
            kind == .soft
        case .hardToSoft:
            kind != .soft
        }
    }

    private func isInScope(_ line: MarkdownParagraphLine) -> Bool {
        switch scope {
        case .document:
            return true
        case let .selection(range):
            let terminator = NSRange(location: line.end, length: line.terminatorEnd - line.end)
            return NSIntersectionRange(range, terminator).length > 0
        }
    }

    private func trailingBackslashCount(endingAt end: Int, lineStart: Int) -> Int {
        var count = 0
        while end - count > lineStart, units[end - count - 1] == MarkdownUnit.backslash {
            count += 1
        }
        return count
    }

    /// Whether the `*`, `_` or `~` run ending at `end` changes how it flanks when the
    /// unit after it changes between a line ending and a backslash. A line ending is
    /// whitespace and a backslash punctuation, so the run can open after a backslash
    /// when whitespace or punctuation precedes it, and then pair with a later run.
    private func opensDelimiterRun(endingAt end: Int, lineStart: Int) -> Bool {
        guard end > lineStart else { return false }
        let marker = units[end - 1]
        guard marker == MarkdownUnit.asterisk || marker == MarkdownUnit.underscore || marker == MarkdownUnit.tilde
        else {
            return false
        }
        var start = end - 1
        while start > lineStart, units[start - 1] == marker {
            start -= 1
        }
        guard start > lineStart else { return true }
        return MarkdownCharacterGroup(endingAt: start, in: units) != .other
    }

    /// Whether the text before `end` ends in what may be a GFM literal autolink
    /// (`www.`, `http://`): such a link runs to the next whitespace, so it would take a
    /// backslash written after it, and loses one taken away; and where the paragraph
    /// ends decides whether trailing punctuation such as `**` belongs to it.
    private func endsInLiteralAutolink(at end: Int, lineStart: Int) -> Bool {
        var start = end
        while start > lineStart, !MarkdownUnit.isSpaceOrTab(units[start - 1]) {
            start -= 1
        }
        return containsLiteralAutolink(from: start, to: end)
    }

    private func containsLiteralAutolink(from start: Int, to end: Int) -> Bool {
        MarkdownParagraphScanner.contains(Self.schemeSeparator, in: units, from: start, to: end)
            || MarkdownParagraphScanner.contains(Self.wwwPrefix, in: units, from: start, to: end)
    }

    private static let schemeSeparator = Array("://".utf16)

    /// MDX reads a `<` before a line ending as text, but rejects one before a backslash
    /// or at the end of a paragraph, where a tag name should follow.
    private func endsInMDXLessThan(_ line: MarkdownParagraphLine) -> Bool {
        guard fileKind == .mdx else { return false }
        var end = line.end
        while end > line.contentStart, MarkdownUnit.isSpaceOrTab(units[end - 1]) {
            end -= 1
        }
        return end > line.contentStart && units[end - 1] == MarkdownUnit.lessThan
    }

    private static let wwwPrefix = Array("www.".utf16)

    /// GFM can consume code or math delimiters as part of a URL. Pairing one
    /// with a later opener would corrupt the rest of this paragraph's scan.
    private func hasAmbiguousLiteralAutolink(_ line: MarkdownParagraphLine) -> Bool {
        var start = line.contentStart
        for index in start ..< line.end {
            let unit = units[index]
            if MarkdownUnit.isSpaceOrTab(unit) {
                start = index + 1
            } else if unit == MarkdownUnit.backtick || unit == MarkdownUnit.dollar {
                if containsLiteralAutolink(from: start, to: index) { return true }
                start = index + 1
            }
        }
        return false
    }

    /// GFM consumes the line ending after a bare task marker. Also avoid
    /// creating a task by removing the backslash immediately after a marker.
    private func isStandaloneTaskMarker(_ line: MarkdownParagraphLine) -> Bool {
        let start = line.contentStart
        guard line.end - start >= 3, units[start] == MarkdownUnit.openBracket,
              units[start + 2] == MarkdownUnit.closeBracket,
              MarkdownUnit.isSpaceOrTab(units[start + 1]) || MarkdownUnit.lowercased(units[start + 1]) == 0x78
        else { return false }
        // A later paragraph in the same item has indentation but no list marker.
        guard let marker = units[line.start ..< start].last(where: { !MarkdownUnit.isSpaceOrTab($0) }),
              marker != MarkdownUnit.greaterThan else { return false }
        let end = units[line.end - 1] == MarkdownUnit.backslash ? line.end - 1 : line.end
        return units[(start + 3) ..< end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    /// A list marker followed only by whitespace.
    private func isEmptyListItemMarker(from start: Int, to end: Int) -> Bool {
        var index = start
        if index < end, units[index] == MarkdownUnit.dash || units[index] == MarkdownUnit.plus
            || units[index] == MarkdownUnit.asterisk
        {
            index += 1
        } else {
            while index < end, MarkdownUnit.isASCIIDigit(units[index]) {
                index += 1
            }
            guard index > start, index - start <= 9, index < end,
                  units[index] == MarkdownUnit.dot || units[index] == MarkdownUnit.closeParen
            else { return false }
            index += 1
        }
        return index < end && units[index ..< end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    private mutating func skip(_ line: MarkdownParagraphLine, _ reason: LineBreakConversionSkip.Reason) {
        skipped.append(LineBreakConversionSkip(location: line.end, reason: reason))
    }
}
