import Foundation

public enum LineBreakConversionOperation: Equatable, Sendable, CaseIterable {
    case softToHard
    case hardToSoft
    case softToParagraphs
}

public enum LineBreakConversionScope: Equatable, Sendable {
    case document
    case selection(NSRange)
}

public struct LineBreakConversionEdit: Equatable, Sendable {
    public let range: NSRange
    public let replacement: String

    public init(range: NSRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

public struct LineBreakConversionSkip: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case inlineSyntax
        case blockStructure
    }

    public let location: Int
    public let reason: Reason

    public init(location: Int, reason: Reason) {
        self.location = location
        self.reason = reason
    }
}

public struct LineBreakConversion: Equatable, Sendable {
    public let operation: LineBreakConversionOperation
    public let edits: [LineBreakConversionEdit]
    public let skippedLineBreaks: [LineBreakConversionSkip]

    public init(
        operation: LineBreakConversionOperation,
        edits: [LineBreakConversionEdit],
        skippedLineBreaks: [LineBreakConversionSkip]
    ) {
        self.operation = operation
        self.edits = edits
        self.skippedLineBreaks = skippedLineBreaks
    }

    public var convertedLineBreakCount: Int {
        edits.count
    }

    public var isEmpty: Bool {
        edits.isEmpty
    }

    public func applied(to source: String) -> String {
        replacing(NSRange(location: 0, length: (source as NSString).length), in: source)
    }

    public func combinedEdit(in source: String) -> LineBreakConversionEdit? {
        guard let first = edits.first, let last = edits.last else { return nil }
        let range = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        return LineBreakConversionEdit(range: range, replacement: replacing(range, in: source))
    }

    public var convertedRanges: [NSRange] {
        var delta = 0
        return edits.map { edit in
            let length = (edit.replacement as NSString).length
            defer { delta += length - edit.range.length }
            return NSRange(location: edit.range.location + delta, length: length)
        }
    }

    public func convertedRange(for range: NSRange) -> NSRange {
        guard range.location != NSNotFound, !edits.isEmpty else { return range }
        let start = convertedOffset(for: range.location, isEnd: false)
        guard range.length > 0 else { return NSRange(location: start, length: 0) }
        let end = convertedOffset(for: NSMaxRange(range), isEnd: true)
        return NSRange(location: start, length: max(0, end - start))
    }

    private func convertedOffset(for offset: Int, isEnd: Bool) -> Int {
        var delta = 0
        for edit in edits {
            let start = edit.range.location
            let length = (edit.replacement as NSString).length
            if offset < start { return offset + delta }
            if edit.range.length == 0, offset == start { return start + delta + length }
            if offset == start { return start + delta }
            if offset < NSMaxRange(edit.range) { return start + delta + (isEnd ? length : 0) }
            delta += length - edit.range.length
        }
        return offset + delta
    }

    private func replacing(_ range: NSRange, in source: String) -> String {
        let storage = source as NSString
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= storage.length else { return "" }
        let rangeEnd = NSMaxRange(range)
        var result = ""
        result.reserveCapacity(range.length)
        var cursor = range.location
        for edit in edits {
            let editStart = edit.range.location
            let editEnd = NSMaxRange(edit.range)
            // Guard against unsorted or overlapping caller-supplied edits (BUG-18).
            guard editStart >= cursor, edit.range.length >= 0, editEnd <= rangeEnd else { continue }
            if editStart > cursor {
                result += storage.substring(with: NSRange(location: cursor, length: editStart - cursor))
            }
            result += edit.replacement
            cursor = editEnd
        }
        if cursor < rangeEnd {
            result += storage.substring(with: NSRange(location: cursor, length: rangeEnd - cursor))
        }
        return result
    }
}

/// Plans Format ▸ Line Breaks source conversions.
public enum LineBreakConverter {
    public static func convert(
        _ operation: LineBreakConversionOperation,
        in source: String,
        scope: LineBreakConversionScope = .document,
        fileKind: FileKind = .markdown
    ) -> LineBreakConversion {
        let units = Array(source.utf16)
        var planner = LineBreakPlanner(units: units, operation: operation, scope: scope, fileKind: fileKind)
        let stopAfter: Int? = if case let .selection(range) = scope { NSMaxRange(range) } else { nil }
        let paragraphs = MarkdownParagraphScanner.paragraphs(
            in: units, from: bodyStart(of: source, units: units), fileKind: fileKind, stopAfterUTF16: stopAfter
        )
        for paragraph in paragraphs {
            planner.plan(paragraph)
        }
        return LineBreakConversion(operation: operation, edits: planner.edits, skippedLineBreaks: planner.skipped)
    }

    private static func bodyStart(of source: String, units: [UInt16]) -> Int {
        if let frontmatter = MarkdownFenceScanner.frontmatter(in: source) { return NSMaxRange(frontmatter.range) }
        return units.first == MarkdownUnit.byteOrderMark ? 1 : 0
    }
}

private enum MarkdownLineBreakKind { case soft, backslash, spaces }

private struct LineBreakPlanner {
    private static let schemeSeparator = Array("://".utf16)
    private static let wwwPrefix = Array("www.".utf16)

    let units: [UInt16]
    let operation: LineBreakConversionOperation
    let scope: LineBreakConversionScope
    let fileKind: FileKind
    private(set) var edits: [LineBreakConversionEdit] = []
    private(set) var skipped: [LineBreakConversionSkip] = []

    mutating func plan(_ paragraph: MarkdownParagraph) {
        let candidates = paragraph.lines.indices.dropLast().filter {
            isInScope(paragraph.lines[$0]) && appliesTo(kind(of: paragraph.lines[$0]))
        }
        guard !candidates.isEmpty else { return }
        if paragraph.lines.contains(where: hasAmbiguousLiteralAutolink) {
            skipped.append(contentsOf: candidates.map {
                LineBreakConversionSkip(location: paragraph.lines[$0].end, reason: .inlineSyntax)
            })
            return
        }
        let inline = MarkdownInlineLineEndings(
            paragraph: paragraph, units: units, fileKind: fileKind, findsSpans: operation == .softToParagraphs
        )
        var autolinkFollows = Array(repeating: false, count: paragraph.lines.count)
        if operation == .softToParagraphs {
            for idx in paragraph.lines.indices.dropLast().reversed() {
                let next = paragraph.lines[idx + 1]
                autolinkFollows[idx] = autolinkFollows[idx + 1]
                    || containsLiteralAutolink(from: next.contentStart, to: next.end)
            }
        }
        for idx in candidates {
            let line = paragraph.lines[idx]
            if idx == 0, case .listItem = paragraph.containers.last, isStandaloneTaskMarker(line) {
                skip(line, .blockStructure); continue
            }
            if inline.isProtected[idx] || inline.isInsideSpan[idx] || autolinkFollows[idx] {
                skip(line, .inlineSyntax); continue
            }
            switch operation {
            case .softToHard: hardenSoftBreak(after: line, before: paragraph.lines[idx + 1])
            case .hardToSoft: softenHardBreak(after: line, before: paragraph.lines[idx + 1])
            case .softToParagraphs: splitParagraph(paragraph, before: paragraph.lines[idx + 1], after: line)
            }
        }
    }

    private mutating func hardenSoftBreak(after line: MarkdownParagraphLine, before next: MarkdownParagraphLine) {
        if opensDelimiterRun(endingAt: line.end, lineStart: line.contentStart)
            || endsInLiteralAutolink(at: line.end, lineStart: line.contentStart)
            || endsInMDXLessThan(line)
        { return skip(line, .inlineSyntax) }
        if isEmptyListItemMarker(from: line.contentStart, to: line.end)
            || createsTable(header: line, before: next, headerEnd: line.end, appendingBackslash: true)
        { return skip(line, .blockStructure) }
        edits.append(LineBreakConversionEdit(range: NSRange(location: line.end, length: 0), replacement: "\\"))
    }

    private mutating func softenHardBreak(after line: MarkdownParagraphLine, before next: MarkdownParagraphLine) {
        switch kind(of: line) {
        case .soft: return
        case .backslash:
            let backslash = line.end - 1
            if opensDelimiterRun(endingAt: backslash, lineStart: line.contentStart)
                || endsInLiteralAutolink(at: backslash, lineStart: line.contentStart)
            { return skip(line, .inlineSyntax) }
            let editStart = softEndingStart(before: backslash, lineStart: line.contentStart)
            if MarkdownParagraphScanner.startsBlockOnItsOwn(
                at: line.contentStart, lineEnd: editStart, units: units, fileKind: fileKind
            ) || createsTable(header: line, before: next, headerEnd: editStart, appendingBackslash: false) {
                return skip(line, .blockStructure)
            }
            edits.append(LineBreakConversionEdit(
                range: NSRange(location: editStart, length: line.end - editStart),
                replacement: ""
            ))
        case .spaces:
            let editStart = softEndingStart(before: line.end, lineStart: line.contentStart)
            edits.append(LineBreakConversionEdit(
                range: NSRange(location: editStart, length: line.end - editStart),
                replacement: ""
            ))
        }
    }

    private func softEndingStart(before end: Int, lineStart: Int) -> Int {
        guard let start = hardSpacesStart(before: end, lineStart: lineStart) else { return end }
        return start + trailingBackslashCount(endingAt: start, lineStart: lineStart) % 2
    }

    private func hardSpacesStart(before end: Int, lineStart: Int) -> Int? {
        var start = end
        while start > lineStart, units[start - 1] == MarkdownUnit.space {
            start -= 1
        }
        guard end - start >= 2, start == lineStart || units[start - 1] != MarkdownUnit.tab else { return nil }
        return start
    }

    private func createsTable(
        header: MarkdownParagraphLine, before next: MarkdownParagraphLine, headerEnd: Int, appendingBackslash: Bool
    ) -> Bool {
        let scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind)
        guard scanner.looksLikeDelimiterRow(from: next.contentStart, to: next.end) else { return false }
        guard let cells = scanner.delimiterRowCellCount(from: next.contentStart, to: next.end) else { return true }
        return scanner.tableRowCellCount(
            from: header.contentStart,
            to: headerEnd,
            appendingBackslash: appendingBackslash
        ) == cells
    }

    private mutating func splitParagraph(
        _ paragraph: MarkdownParagraph, before next: MarkdownParagraphLine, after line: MarkdownParagraphLine
    ) {
        if endsInMDXLessThan(line) || endsInLiteralAutolink(at: line.end, lineStart: line.contentStart) {
            return skip(line, .inlineSyntax)
        }
        guard !MarkdownParagraphScanner.startsBlockAfterBlankLine(
            at: next.contentStart, lineEnd: next.end, units: units, fileKind: fileKind
        ) else { return skip(line, .blockStructure) }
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

    private func kind(of line: MarkdownParagraphLine) -> MarkdownLineBreakKind {
        if hardSpacesStart(before: line.end, lineStart: line.contentStart) != nil { return .spaces }
        return trailingBackslashCount(endingAt: line.end, lineStart: line.contentStart) % 2 == 1 ? .backslash : .soft
    }

    private func appliesTo(_ kind: MarkdownLineBreakKind) -> Bool {
        operation == .hardToSoft ? kind != .soft : kind == .soft
    }

    private func isInScope(_ line: MarkdownParagraphLine) -> Bool {
        switch scope {
        case .document: true
        case let .selection(range):
            NSIntersectionRange(range, NSRange(location: line.end, length: line.terminatorEnd - line.end)).length > 0
        }
    }

    private func trailingBackslashCount(endingAt end: Int, lineStart: Int) -> Int {
        var count = 0
        while end - count > lineStart, units[end - count - 1] == MarkdownUnit.backslash {
            count += 1
        }
        return count
    }

    private func opensDelimiterRun(endingAt end: Int, lineStart: Int) -> Bool {
        guard end > lineStart else { return false }
        let marker = units[end - 1]
        guard marker == MarkdownUnit.asterisk || marker == MarkdownUnit.underscore || marker == MarkdownUnit.tilde
        else { return false }
        var start = end - 1
        while start > lineStart, units[start - 1] == marker {
            start -= 1
        }
        return start == lineStart || MarkdownCharacterGroup(endingAt: start, in: units) != .other
    }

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

    private func endsInMDXLessThan(_ line: MarkdownParagraphLine) -> Bool {
        guard fileKind == .mdx else { return false }
        var end = line.end
        while end > line.contentStart, MarkdownUnit.isSpaceOrTab(units[end - 1]) {
            end -= 1
        }
        return end > line.contentStart && units[end - 1] == MarkdownUnit.lessThan
    }

    private func hasAmbiguousLiteralAutolink(_ line: MarkdownParagraphLine) -> Bool {
        var start = line.contentStart
        for idx in start ..< line.end {
            let unit = units[idx]
            if MarkdownUnit.isSpaceOrTab(unit) {
                start = idx + 1
            } else if unit == MarkdownUnit.backtick || unit == MarkdownUnit.dollar {
                if containsLiteralAutolink(from: start, to: idx) { return true }
                start = idx + 1
            }
        }
        return false
    }

    private func isStandaloneTaskMarker(_ line: MarkdownParagraphLine) -> Bool {
        let start = line.contentStart
        guard line.end - start >= 3, units[start] == MarkdownUnit.openBracket,
              units[start + 2] == MarkdownUnit.closeBracket,
              MarkdownUnit.isSpaceOrTab(units[start + 1]) || MarkdownUnit.lowercased(units[start + 1]) == 0x78
        else { return false }
        guard let marker = units[line.start ..< start].last(where: { !MarkdownUnit.isSpaceOrTab($0) }),
              marker != MarkdownUnit.greaterThan else { return false }
        let end = units[line.end - 1] == MarkdownUnit.backslash ? line.end - 1 : line.end
        return units[(start + 3) ..< end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    private func isEmptyListItemMarker(from start: Int, to end: Int) -> Bool {
        var idx = start
        if idx < end,
           units[idx] == MarkdownUnit.dash || units[idx] == MarkdownUnit.plus || units[idx] == MarkdownUnit.asterisk
        {
            idx += 1
        } else {
            while idx < end, MarkdownUnit.isASCIIDigit(units[idx]) {
                idx += 1
            }
            guard idx > start, idx - start <= 9, idx < end,
                  units[idx] == MarkdownUnit.dot || units[idx] == MarkdownUnit.closeParen else { return false }
            idx += 1
        }
        return idx < end && units[idx ..< end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    private mutating func skip(_ line: MarkdownParagraphLine, _ reason: LineBreakConversionSkip.Reason) {
        skipped.append(LineBreakConversionSkip(location: line.end, reason: reason))
    }
}
