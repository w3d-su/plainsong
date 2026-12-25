import Foundation
import MarkdownCore
import SwiftTreeSitter

public struct WYSIWYGTableParseRange: Equatable, Sendable {
    public let range: NSRange
    public let leadingCut: Int?
    public let trailingCut: Int?

    public init(range: NSRange, leadingCut: Int? = nil, trailingCut: Int? = nil) {
        self.range = range
        self.leadingCut = leadingCut
        self.trailingCut = trailingCut
    }
}

public struct WYSIWYGTableRegion: Equatable, Sendable {
    public enum RawReason: Equatable, Sendable {
        case nested
        case overCaps
        case truncated
        case containsTab
        case structureMismatch
        case inconsistentLeadingPipe
        case extraCells
        case unanchoredFirstColumn
    }

    public enum Placement: Equatable, Sendable {
        case complete, nested, truncated
    }

    public static let maximumRowCount = 500
    public static let maximumColumnCount = 32
    public static let maximumSourceLength = 32 * 1024

    public let sourceRange: NSRange
    public let rows: [MarkdownTableRowStructure]
    public let alignments: [MarkdownTableRowStructure.Alignment]
    public let rawReason: RawReason?

    public init(
        sourceRange: NSRange, rows: [MarkdownTableRowStructure],
        alignments: [MarkdownTableRowStructure.Alignment], rawReason: RawReason?
    ) {
        self.sourceRange = sourceRange
        self.rows = rows
        self.alignments = alignments
        self.rawReason = rawReason
    }

    public static func raw(_ reason: RawReason, sourceRange: NSRange) -> Self {
        Self(sourceRange: sourceRange, rows: [], alignments: [], rawReason: reason)
    }

    public var isEligible: Bool {
        rawReason == nil
    }

    public var columnCount: Int {
        alignments.count
    }

    public func structuralRanges(ofRow index: Int) -> [NSRange] {
        let row = rows[index]
        guard index != 1 else { return row.lineRange.length > 0 ? [row.lineRange] : [] }
        var ranges: [NSRange] = []
        var cursor = row.lineRange.location
        for cell in row.cells {
            if cell.contentRange.location > cursor {
                ranges.append(NSRange(location: cursor, length: cell.contentRange.location - cursor))
            }
            cursor = max(cursor, NSMaxRange(cell.contentRange))
        }
        if NSMaxRange(row.lineRange) > cursor {
            ranges.append(NSRange(location: cursor, length: NSMaxRange(row.lineRange) - cursor))
        }
        return ranges
    }

    static func make(
        sourceRange: NSRange,
        sourceText: String,
        rows parsedRows: [MarkdownTableRowStructure?],
        parsedPipeOffsets: [[Int]],
        placement: Placement
    ) -> Self {
        if placement == .nested { return .raw(.nested, sourceRange: sourceRange) }
        // Check column cap in `.overCaps` before `.truncated`/`.containsTab`/`.structureMismatch` (BUG-13).
        let overColumnCap = (parsedRows.first?.map(\.cells.count) ?? 0) > maximumColumnCount
        if parsedRows.count > maximumRowCount || sourceRange.length > maximumSourceLength || overColumnCap {
            return .raw(.overCaps, sourceRange: sourceRange)
        }
        if placement == .truncated { return .raw(.truncated, sourceRange: sourceRange) }
        if sourceText.utf16.contains(0x0009) { return .raw(.containsTab, sourceRange: sourceRange) }
        let rows = parsedRows.compactMap { $0 }
        guard rows.count >= 2, rows.count == parsedRows.count, parsedPipeOffsets.count == rows.count,
              zip(rows, parsedPipeOffsets).allSatisfy({ $0.pipeOffsets == $1 }),
              rows[1].isDelimiterRow, rows[1].cells.count == rows[0].cells.count
        else { return .raw(.structureMismatch, sourceRange: sourceRange) }
        let header = rows[0]
        if rows.contains(where: { $0.hasLeadingPipe != header.hasLeadingPipe }) {
            return .raw(.inconsistentLeadingPipe, sourceRange: sourceRange)
        }
        if rows.contains(where: { $0.cells.count > header.cells.count }) {
            return .raw(.extraCells, sourceRange: sourceRange)
        }
        let alignments = rows[1].cells.map(\.alignment)
        if !header.hasLeadingPipe, alignments[0] == .center || alignments[0] == .right {
            return .raw(.unanchoredFirstColumn, sourceRange: sourceRange)
        }
        return Self(sourceRange: sourceRange, rows: rows, alignments: alignments, rawReason: nil)
    }
}

public extension MarkdownSyntaxParser {
    static func tableParseRange(in source: String, expanding range: NSRange) -> WYSIWYGTableParseRange {
        let text = source as NSString
        let (rangeEnd, overflow) = range.location.addingReportingOverflow(range.length)
        guard range.location >= 0, range.length > 0, !overflow, rangeEnd <= text.length else {
            return WYSIWYGTableParseRange(range: range)
        }
        let lines = MarkdownTableLineScanner(text: text)
        var start = range.location
        var end = rangeEnd
        var leadingCut: Int?
        var trailingCut: Int?

        if let block = lines.tableBlock(containing: lines.lineStart(containing: range.location)) {
            if block.start < start { start = block.start }
            leadingCut = block.startIsCut ? block.start : nil
        }
        if let block = lines.tableBlock(containing: lines.lineStart(containing: rangeEnd - 1)) {
            let blockEnd = lines.nextLineStart(afterContentsEnd: block.contentsEnd)
            if blockEnd > end { end = blockEnd }
            trailingCut = block.endIsCut ? block.contentsEnd : nil
        }
        let grown = NSRange(location: start, length: end - start)
        guard grown != range else {
            return WYSIWYGTableParseRange(range: range, leadingCut: leadingCut, trailingCut: trailingCut)
        }
        let context = MarkdownFenceScanner.contextRange(in: source, expanding: grown).clamped(toLength: text.length)
        return WYSIWYGTableParseRange(
            range: context,
            leadingCut: leadingCut == context.location ? leadingCut : nil,
            trailingCut: trailingCut
                .flatMap { lines.nextLineStart(afterContentsEnd: $0) == NSMaxRange(context) ? $0 : nil }
        )
    }
}

extension MarkdownSyntaxParser {
    func appendTableRegions(
        from node: Node, fragment: NSString, parseRange: WYSIWYGTableParseRange,
        fragmentBase: Int? = nil, isNested: Bool = false, to regions: inout [WYSIWYGTableRegion]
    ) {
        switch node.nodeType {
        case "pipe_table":
            regions.append(tableRegion(
                from: node, fragment: fragment, parseRange: parseRange,
                base: fragmentBase ?? parseRange.range.location, isNested: isNested
            ))
            return
        case "paragraph", "inline", "fenced_code_block", "indented_code_block", "minus_metadata", "plus_metadata",
             "html_block":
            return
        default: break
        }
        let childNested = isNested || !(node.nodeType == "document" || node.nodeType == "section")
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx) {
                appendTableRegions(
                    from: child, fragment: fragment, parseRange: parseRange,
                    fragmentBase: fragmentBase, isNested: childNested, to: &regions
                )
            }
        }
    }

    func tableRegion(
        from table: Node, fragment: NSString, parseRange: WYSIWYGTableParseRange, base: Int, isNested: Bool
    ) -> WYSIWYGTableRegion {
        let lines = MarkdownTableLineScanner(text: fragment)
        var rows: [MarkdownTableRowStructure?] = []
        var pipeOffsets: [[Int]] = []
        var firstLineStart: Int?
        var lastContentsEnd = 0
        for idx in 0 ..< table.childCount {
            guard let row = table.child(at: idx),
                  let rowType = row.nodeType,
                  rowType == "pipe_table_header" || rowType == "pipe_table_delimiter_row" || rowType == "pipe_table_row"
            else { continue }
            let lineStart = lines.lineStart(containing: nsRange(for: row).location)
            let contentsEnd = lines.contentsEnd(ofLineStartingAt: lineStart)
            firstLineStart = firstLineStart ?? lineStart
            lastContentsEnd = contentsEnd
            let line = fragment.substring(with: NSRange(location: lineStart, length: contentsEnd - lineStart))
            rows.append(MarkdownTableRowStructure(line: line, lineStart: base + lineStart))
            pipeOffsets.append((0 ..< row.childCount).compactMap { pIdx in
                guard let pipe = row.child(at: pIdx), pipe.nodeType == "|" else { return nil }
                return nsRange(for: pipe, offset: base).location
            })
        }
        let localStart = firstLineStart ?? nsRange(for: table).location
        let sourceRange = NSRange(location: base + localStart, length: max(0, lastContentsEnd - localStart))
        let placement: WYSIWYGTableRegion.Placement = isNested ? .nested
            :
            (sourceRange.location == parseRange.leadingCut || NSMaxRange(sourceRange) == parseRange
                .trailingCut ? .truncated : .complete)
        return WYSIWYGTableRegion.make(
            sourceRange: sourceRange,
            sourceText: fragment.substring(with: NSRange(location: localStart, length: sourceRange.length)),
            rows: rows, parsedPipeOffsets: pipeOffsets, placement: placement
        )
    }
}

struct MarkdownTableLineScanner {
    struct Block { let start: Int; let contentsEnd: Int; let startIsCut: Bool; let endIsCut: Bool }
    let text: NSString

    func lineStart(containing offset: Int) -> Int {
        var idx = min(max(offset, 0), text.length)
        if idx > 0, idx < text.length, text.character(at: idx) == 10, text.character(at: idx - 1) == 13 { idx -= 1 }
        while idx > 0 {
            let unit = text.character(at: idx - 1)
            if unit == 10 || unit == 13 { break }
            idx -= 1
        }
        return idx
    }

    func contentsEnd(ofLineStartingAt start: Int) -> Int {
        var idx = start
        while idx < text.length {
            let unit = text.character(at: idx)
            if unit == 10 || unit == 13 { break }
            idx += 1
        }
        return idx
    }

    func nextLineStart(afterContentsEnd end: Int) -> Int {
        guard end < text.length else { return end }
        return (text.character(at: end) == 13 && end + 1 < text.length && text.character(at: end + 1) == 10) ? end + 2 :
            end + 1
    }

    func previousLineStart(before start: Int) -> Int? {
        guard start > 0 else { return nil }
        var term = start - 1
        if text.character(at: term) == 10, term > 0, text.character(at: term - 1) == 13 { term -= 1 }
        return lineStart(containing: term)
    }

    func tableBlock(containing lineStart: Int) -> Block? {
        let limit = WYSIWYGTableRegion.maximumSourceLength
        let edgeEnd = contentsEnd(ofLineStartingAt: lineStart)
        guard !isBlank(lineStart, edgeEnd) else { return nil }
        var hasDelimiter = isDelimiterShaped(lineStart, edgeEnd)

        var start = lineStart
        var startIsCut = false
        while let prev = previousLineStart(before: start) {
            let prevEnd = contentsEnd(ofLineStartingAt: prev)
            guard !isBlank(prev, prevEnd), !startsBlockInterrupter(prev, prevEnd, includeFences: false) else { break }
            guard lineStart - prev <= limit else { startIsCut = true; break }
            hasDelimiter = hasDelimiter || isDelimiterShaped(prev, prevEnd)
            start = prev
        }

        var end = edgeEnd
        var endIsCut = false
        while end < text.length {
            let next = nextLineStart(afterContentsEnd: end)
            guard next < text.length else { break }
            let nextEnd = contentsEnd(ofLineStartingAt: next)
            guard !isBlank(next, nextEnd), !startsBlockInterrupter(next, nextEnd, includeFences: true) else { break }
            guard nextEnd - edgeEnd <= limit else { endIsCut = true; break }
            hasDelimiter = hasDelimiter || isDelimiterShaped(next, nextEnd)
            end = nextEnd
        }
        return hasDelimiter ? Block(start: start, contentsEnd: end, startIsCut: startIsCut, endIsCut: endIsCut) : nil
    }

    private func isBlank(_ start: Int, _ end: Int) -> Bool {
        (start ..< end).allSatisfy { let unit = text.character(at: $0); return unit == 32 || unit == 9 }
    }

    private func isDelimiterShaped(_ start: Int, _ end: Int) -> Bool {
        var hasPipe = false; var hasDash = false
        for idx in start ..< end {
            switch text.character(at: idx) {
            case 124: hasPipe = true
            case 45: hasDash = true
            case 32, 9, 58: continue
            default: return false
            }
        }
        return hasPipe && hasDash
    }

    /// Stops table block expansion at ATX headings, blockquotes, and (downward) fenced code blocks (BUG-13).
    private func startsBlockInterrupter(_ start: Int, _ end: Int, includeFences: Bool) -> Bool {
        var idx = start
        var spaces = 0
        while idx < end, text.character(at: idx) == 32, spaces < 4 {
            idx += 1; spaces += 1
        }
        guard spaces <= 3, idx < end else { return false }
        let first = text.character(at: idx)
        if first == 0x3E { return true }
        if first == 0x23 {
            var hashes = 0
            while idx + hashes < end, text.character(at: idx + hashes) == 0x23 {
                hashes += 1
            }
            return (1 ... 6)
                .contains(hashes) &&
                (idx + hashes == end || text.character(at: idx + hashes) == 32 || text.character(at: idx + hashes) == 9)
        }
        if includeFences, first == 0x60 || first == 0x7E {
            var run = 0
            while idx + run < end, text.character(at: idx + run) == first {
                run += 1
            }
            return run >= 3
        }
        return false
    }
}
