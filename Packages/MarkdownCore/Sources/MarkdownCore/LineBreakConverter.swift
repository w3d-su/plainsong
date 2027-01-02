import Foundation

/// A source rewrite of the line breaks inside paragraphs (Format ▸ Line Breaks).
public enum LineBreakConversionOperation: Equatable, Sendable, CaseIterable {
    case softToHard, hardToSoft, softToParagraphs
}

/// Which line breaks a conversion considers.
public enum LineBreakConversionScope: Equatable, Sendable { case document, selection(NSRange) }

/// One replacement, in UTF-16 offsets of the source the conversion was planned on.
public struct LineBreakConversionEdit: Equatable, Sendable {
    public let range: NSRange, replacement: String
    public init(range: NSRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

/// A line break the operation applies to that the conversion left as it is.
public struct LineBreakConversionSkip: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case inlineSyntax, blockStructure }
    public let location: Int, reason: Reason
    public init(location: Int, reason: Reason) {
        self.location = location
        self.reason = reason
    }
}

/// The edits a line-break conversion plans, for an editor to preview and then apply as
/// one change and one Undo step. Edits are in ascending source order and never overlap.
public struct LineBreakConversion: Equatable, Sendable {
    public let operation: LineBreakConversionOperation
    public let edits: [LineBreakConversionEdit], skippedLineBreaks: [LineBreakConversionSkip]

    public init(
        operation: LineBreakConversionOperation,
        edits: [LineBreakConversionEdit],
        skippedLineBreaks: [LineBreakConversionSkip]
    ) {
        self.operation = operation
        self.edits = edits
        self.skippedLineBreaks = skippedLineBreaks
    }

    /// One edit per converted line break.
    public var convertedLineBreakCount: Int {
        edits.count
    }

    public var isEmpty: Bool {
        edits.isEmpty
    }

    /// `source` with every edit applied. `source` must be the text the conversion was
    /// planned on.
    public func applied(to source: String) -> String {
        replacing(NSRange(0, (source as NSString).length), in: source)
    }

    /// One replacement spanning the first edit to the last, so an editor can apply the
    /// conversion as a single text change; `nil` when there is nothing to change.
    public func combinedEdit(in source: String) -> LineBreakConversionEdit? {
        guard let first = edits.first, let last = edits.last else { return nil }
        let range = NSRange(first.range.location, NSMaxRange(last.range) - first.range.location)
        return LineBreakConversionEdit(range: range, replacement: replacing(range, in: source))
    }

    /// Where each edit's replacement lies in the converted text, in UTF-16 offsets.
    public var convertedRanges: [NSRange] {
        var delta = 0
        return edits.map { edit in
            let len = (edit.replacement as NSString).length
            defer { delta += len - edit.range.length }
            return NSRange(edit.range.location + delta, len)
        }
    }

    /// Maps a range of the source, such as the selection, into the converted text.
    /// Text inserted where the range ends is included and text inserted where it starts
    /// is not, so a selection keeps covering what it covered; a caret at an insertion
    /// point moves past the inserted text, as typing there would.
    public func convertedRange(for range: NSRange) -> NSRange {
        guard range.location != NSNotFound, !edits.isEmpty else { return range }
        let start = convertedOffset(for: range.location, isEnd: false)
        guard range.length > 0 else { return NSRange(start, 0) }
        return NSRange(start, max(0, convertedOffset(for: NSMaxRange(range), isEnd: true) - start))
    }

    private func convertedOffset(for offset: Int, isEnd: Bool) -> Int {
        var delta = 0
        for edit in edits {
            let start = edit.range.location, len = (edit.replacement as NSString).length
            if offset < start { return offset + delta }
            if edit.range.length == 0, offset == start { return start + delta + len }
            if offset == start { return start + delta }
            if offset < NSMaxRange(edit.range) { return start + delta + (isEnd ? len : 0) }
            delta += len - edit.range.length
        }
        return offset + delta
    }

    /// `range` of `source` with the edits inside it applied.
    private func replacing(_ range: NSRange, in source: String) -> String {
        let storage = source as NSString
        guard range.fits(inUTF16Length: storage.length) else { return "" }
        let rangeEnd = NSMaxRange(range)
        var result = "", cursor = range.location
        result.reserveCapacity(range.length)
        for edit in edits {
            let start = edit.range.location, end = NSMaxRange(edit.range)
            // Guard against unsorted or overlapping caller-supplied edits (BUG-18).
            guard start >= cursor, edit.range.length >= 0, end <= rangeEnd else { continue }
            if start > cursor { result += storage.slice(cursor, start - cursor) }
            result += edit.replacement
            cursor = end
        }
        if cursor < rangeEnd { result += storage.slice(cursor, rangeEnd - cursor) }
        return result
    }
}

/// Plans Format ▸ Line Breaks source conversions.
public enum LineBreakConverter {
    public static func convert(
        _ operation: LineBreakConversionOperation, in source: String,
        scope: LineBreakConversionScope = .document, fileKind: FileKind = .markdown
    ) -> LineBreakConversion {
        let units = Array(source.utf16)
        var planner = LineBreakPlanner(units: units, operation: operation, scope: scope, fileKind: fileKind)
        let stopAfter: Int? = if case let .selection(range) = scope { NSMaxRange(range) } else { nil }
        let start = MarkdownFenceScanner.frontmatter(in: source).map { NSMaxRange($0.range) }
            ?? (units.first == 0xFEFF ? 1 : 0)
        for paragraph in MarkdownParagraphScanner.paragraphs(
            in: units, from: start, fileKind: fileKind, stopAfterUTF16: stopAfter
        ) {
            planner.plan(paragraph)
        }
        return LineBreakConversion(operation: operation, edits: planner.edits, skippedLineBreaks: planner.skipped)
    }
}

/// What ends a paragraph line, as CommonMark reads it.
private enum MarkdownLineBreakKind { case soft, backslash, spaces }

private struct LineBreakPlanner {
    private static let schemeSep = Array("://".utf16), wwwPrefix = Array("www.".utf16)

    let units: [UInt16], operation: LineBreakConversionOperation, scope: LineBreakConversionScope, fileKind: FileKind
    private(set) var edits: [LineBreakConversionEdit] = [], skipped: [LineBreakConversionSkip] = []

    mutating func plan(_ paragraph: MarkdownParagraph) {
        let candidates = paragraph.lines.indices.dropLast().filter { isCandidate(paragraph.lines[$0]) }
        guard !candidates.isEmpty else { return }
        if paragraph.lines.contains(where: hasAmbiguousAutolink) {
            skipped += candidates
                .map { LineBreakConversionSkip(location: paragraph.lines[$0].end, reason: .inlineSyntax) }
            return
        }
        let inline = MarkdownInlineLineEndings(
            paragraph: paragraph, units: units, fileKind: fileKind, findsSpans: operation == .softToParagraphs
        )
        // micromark reads no literal autolink after an unclosed `[` earlier in the
        // paragraph, so a new paragraph before one can turn its text into a link.
        var autolinkFollows = Array(repeating: false, count: paragraph.lines.count)
        if operation == .softToParagraphs {
            for idx in paragraph.lines.indices.dropLast().reversed() {
                let next = paragraph.lines[idx + 1]
                autolinkFollows[idx] = autolinkFollows[idx + 1] || containsAutolink(next.contentStart, next.end)
            }
        }
        for idx in candidates {
            let line = paragraph.lines[idx]
            if idx == 0, case .listItem = paragraph.containers.last, isStandaloneTaskMarker(line) {
                skipped.append(.init(location: line.end, reason: .blockStructure))
                continue
            }
            if inline.isProtected[idx] || inline.isInsideSpan[idx] || autolinkFollows[idx] {
                skipped.append(.init(location: line.end, reason: .inlineSyntax))
                continue
            }
            applyBreak(paragraph, idx: idx, line: line, next: paragraph.lines[idx + 1])
        }
    }

    private mutating func applyBreak(
        _ paragraph: MarkdownParagraph, idx _: Int, line: MarkdownParagraphLine, next: MarkdownParagraphLine
    ) {
        switch operation {
        case .softToHard: applySoftToHard(line: line, next: next)
        case .hardToSoft: applyHardToSoft(line: line, next: next)
        case .softToParagraphs:
            if endsInMDXLT(line) || endsInAutolink(line.end, line.contentStart) {
                skipped.append(.init(location: line.end, reason: .inlineSyntax))
                return
            }
            guard !MarkdownParagraphScanner.startsBlockAfterBlankLine(
                at: next.contentStart, lineEnd: next.end, units: units, fileKind: fileKind
            ) else {
                skipped.append(.init(location: line.end, reason: .blockStructure))
                return
            }
            let blank = paragraph.blankLinePrefix + String(
                decoding: units[line.end ..< line.terminatorEnd],
                as: UTF16.self
            )
            edits.append(.init(
                range: NSRange(next.start, next.keepsPrefix ? 0 : next.contentStart - next.start),
                replacement: next.keepsPrefix ? blank : blank + paragraph.continuationPrefix
            ))
        }
    }

    private mutating func applySoftToHard(line: MarkdownParagraphLine, next: MarkdownParagraphLine) {
        if opensDelimiter(line.end, line.contentStart) || endsInAutolink(line.end, line.contentStart) ||
            endsInMDXLT(line)
        {
            skipped.append(.init(location: line.end, reason: .inlineSyntax))
            return
        }
        let emptyList = MarkdownParagraphScanner.listMarkerLength(in: units, at: line.contentStart, to: line.end)
            .map {
                line.contentStart + $0 < line.end && units[(line.contentStart + $0) ..< line.end]
                    .allSatisfy(\.isSpaceOrTab)
            } ?? false
        if emptyList || createsTable(line, before: next, headerEnd: line.end, addingSlash: true) {
            skipped.append(.init(location: line.end, reason: .blockStructure))
            return
        }
        edits.append(.init(range: NSRange(line.end, 0), replacement: "\\"))
    }

    private mutating func applyHardToSoft(line: MarkdownParagraphLine, next: MarkdownParagraphLine) {
        let breakKind = kind(of: line)
        guard breakKind != .soft else { return }
        let base = breakKind == .backslash ? line.end - 1 : line.end
        if breakKind == .backslash, opensDelimiter(base, line.contentStart) || endsInAutolink(base, line.contentStart) {
            skipped.append(.init(location: line.end, reason: .inlineSyntax))
            return
        }
        let editStart: Int = hardSpacesStart(base, line.contentStart)
            .map { $0 + slashCount($0, line.contentStart) % 2 } ?? base
        if breakKind == .backslash,
           MarkdownParagraphScanner.startsBlockOnItsOwn(
               at: line.contentStart, lineEnd: editStart, units: units, fileKind: fileKind
           ) || createsTable(line, before: next, headerEnd: editStart, addingSlash: false)
        {
            skipped.append(.init(location: line.end, reason: .blockStructure))
            return
        }
        edits.append(.init(range: NSRange(editStart, line.end - editStart), replacement: ""))
    }

    private func isCandidate(_ line: MarkdownParagraphLine) -> Bool {
        if case let .selection(range) = scope,
           NSIntersectionRange(range, NSRange(line.end, line.terminatorEnd - line.end)).length == 0 { return false }
        return operation == .hardToSoft ? kind(of: line) != .soft : kind(of: line) == .soft
    }

    /// A single tab anywhere in the trailing whitespace makes the break soft.
    private func hardSpacesStart(_ end: Int, _ lineStart: Int) -> Int? {
        let start: Int = units[lineStart ..< end].lastIndex { $0 != 0x20 }.map { $0 + 1 } ?? lineStart
        return end - start >= 2 && (start == lineStart || units[start - 1] != 0x09) ? start : nil
    }

    private func slashCount(_ end: Int, _ lineStart: Int) -> Int {
        end - (units[lineStart ..< end].lastIndex { $0 != 0x5C }.map { $0 + 1 } ?? lineStart)
    }

    private func kind(of line: MarkdownParagraphLine) -> MarkdownLineBreakKind {
        if hardSpacesStart(line.end, line.contentStart) != nil { return .spaces }
        return slashCount(line.end, line.contentStart) % 2 == 1 ? .backslash : .soft
    }

    private func createsTable(
        _ header: MarkdownParagraphLine,
        before next: MarkdownParagraphLine,
        headerEnd: Int,
        addingSlash: Bool
    ) -> Bool {
        let scan = MarkdownParagraphScanner(units: units, fileKind: fileKind)
        guard scan.looksLikeDelimiterRow(from: next.contentStart, to: next.end) else { return false }
        guard let cells = scan.delimiterRowCellCount(from: next.contentStart, to: next.end) else { return true }
        return scan
            .tableRowCellCount(from: header.contentStart, to: headerEnd, appendingBackslash: addingSlash) == cells
    }

    private func opensDelimiter(_ end: Int, _ lineStart: Int) -> Bool {
        guard end > lineStart, [0x2A, 0x5F, 0x7E].contains(units[end - 1]) else { return false }
        let start: Int = units[lineStart ..< end].lastIndex { $0 != units[end - 1] }.map { $0 + 1 } ?? lineStart
        return start == lineStart || MarkdownCharacterGroup(in: units, at: start, backward: true) != .other
    }

    private func endsInAutolink(_ end: Int, _ lineStart: Int) -> Bool {
        containsAutolink(units[lineStart ..< end].lastIndex(where: \.isSpaceOrTab).map { $0 + 1 } ?? lineStart, end)
    }

    private func containsAutolink(_ start: Int, _ end: Int) -> Bool {
        units.containsASCIIFolded(Self.schemeSep, from: start, to: end)
            || units.containsASCIIFolded(Self.wwwPrefix, from: start, to: end)
    }

    private func endsInMDXLT(_ line: MarkdownParagraphLine) -> Bool {
        fileKind == .mdx && units[line.contentStart ..< line.end].lastIndex { !$0.isSpaceOrTab }
            .map { units[$0] == 0x3C } == true
    }

    private func hasAmbiguousAutolink(_ line: MarkdownParagraphLine) -> Bool {
        var start = line.contentStart
        for idx in start ..< line.end {
            if units[idx].isSpaceOrTab {
                start = idx + 1
            } else if units[idx] == 0x60 || units[idx] == 0x24 {
                if containsAutolink(start, idx) { return true }
                start = idx + 1
            }
        }
        return false
    }

    /// GFM consumes the line ending after a bare task marker. Also avoid
    /// creating a task by removing the backslash immediately after a marker.
    private func isStandaloneTaskMarker(_ line: MarkdownParagraphLine) -> Bool {
        let start = line.contentStart
        guard line.end - start >= 3, units[start] == 0x5B, units[start + 2] == 0x5D,
              units[start + 1].isSpaceOrTab || units[start + 1].asciiLowercased == 0x78,
              let marker = units[line.start ..< start].last(where: { !$0.isSpaceOrTab }), marker != 0x3E
        else { return false }
        let end = units[line.end - 1] == 0x5C ? line.end - 1 : line.end
        return units[(start + 3) ..< end].allSatisfy(\.isSpaceOrTab)
    }
}
