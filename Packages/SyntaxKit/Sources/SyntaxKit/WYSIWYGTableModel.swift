import Foundation
import MarkdownCore
import SwiftTreeSitter

/// The WYSIWYG parse range grown to whole tables (`docs/table-wysiwyg-gates.md` T1).
public struct WYSIWYGTableParseRange: Equatable, Sendable {
    public let range: NSRange, leadingCut: Int?, trailingCut: Int?

    public init(range: NSRange, leadingCut: Int? = nil, trailingCut: Int? = nil) {
        self.range = range
        self.leadingCut = leadingCut
        self.trailingCut = trailingCut
    }
}

/// One GFM pipe table found by tree-sitter in the WYSIWYG parse range, with the decision
/// whether Experimental WYSIWYG may present it (`docs/table-wysiwyg-gates.md` §1, T1).
///
/// Cell boundaries come from MarkdownCore `MarkdownTableRowStructure`, the definition the
/// table helper (`TableEditing`) uses, so a presented cell is exactly the range Tab selects.
/// A raw table carries no rows: nothing about it is presented.
public struct WYSIWYGTableRegion: Equatable, Sendable {
    /// Why a table stays raw text. The checks run in this order and the first one wins.
    public enum RawReason: Equatable, Sendable {
        case nested, overCaps, truncated, containsTab, structureMismatch
        case inconsistentLeadingPipe, extraCells, unanchoredFirstColumn
    }

    /// Where the grammar found the table relative to the document and the parse range.
    public enum Placement: Equatable, Sendable { case complete, nested, truncated }

    public static let maximumRowCount = 500, maximumColumnCount = 32, maximumSourceLength = 32 * 1024

    public let sourceRange: NSRange, rows: [MarkdownTableRowStructure]
    public let alignments: [MarkdownTableRowStructure.Alignment], rawReason: RawReason?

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

    /// Everything in a row's line that is not cell content: leading spaces, pipes, cell
    /// padding and a trailing pipe. The delimiter row is structure throughout.
    public func structuralRanges(ofRow index: Int) -> [NSRange] {
        let row = rows[index]
        guard index != 1 else { return row.lineRange.length > 0 ? [row.lineRange] : [] }
        var ranges: [NSRange] = [], cursor = row.lineRange.location
        for cell in row.cells {
            if cell.contentRange
                .location > cursor { ranges.append(NSRange(cursor, cell.contentRange.location - cursor)) }
            cursor = max(cursor, NSMaxRange(cell.contentRange))
        }
        if NSMaxRange(row.lineRange) > cursor { ranges.append(NSRange(cursor, NSMaxRange(row.lineRange) - cursor)) }
        return ranges
    }

    /// Decides every §1 rule except the width check, which needs the editor's fonts.
    /// `rows` are the grammar's rows in order, nil where a line has no unescaped pipe;
    /// `parsedPipeOffsets` holds, per row, the absolute offsets of the grammar's `|` nodes.
    static func make(
        sourceRange: NSRange, sourceText: String,
        rows parsedRows: [MarkdownTableRowStructure?], parsedPipeOffsets: [[Int]], placement: Placement
    ) -> Self {
        if placement == .nested { return .raw(.nested, sourceRange: sourceRange) }
        // Check column cap in `.overCaps` before `.truncated`/`.containsTab`/`.structureMismatch` (BUG-13).
        let overCols = (parsedRows.first?.map(\.cells.count) ?? 0) > maximumColumnCount
        if parsedRows.count > maximumRowCount || sourceRange.length > maximumSourceLength || overCols {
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
    /// Grows a line-aligned visible highlight range so a table it starts or ends inside is
    /// parsed whole: column widths depend on every row, so scrolling must never change which
    /// rows a parse sees.
    ///
    /// An edge line that is not blank lies in a block of non-blank lines. When that block
    /// holds a delimiter-shaped line (only spaces, tabs, `|`, `:` and `-`, with at least one
    /// `|` and one `-`), the range grows to the block's edge on that side. Each scan stops
    /// after `WYSIWYGTableRegion.maximumSourceLength` UTF-16 units away from the edge line;
    /// a table larger than that is over the caps and stays raw anyway. Fence and frontmatter
    /// context is restored afterwards, so the range never starts inside fenced code.
    static func tableParseRange(in source: String, expanding range: NSRange) -> WYSIWYGTableParseRange {
        let text = source as NSString, (rangeEnd, ovf) = range.location.addingReportingOverflow(range.length)
        guard range.location >= 0, range.length > 0, !ovf, rangeEnd <= text.length else {
            return WYSIWYGTableParseRange(range: range)
        }
        let lines = MarkdownTableLineScanner(text: text)
        var start = range.location, end = rangeEnd, leadingCut: Int?, trailingCut: Int?
        if let block = lines.tableBlock(containing: range.location) {
            start = min(start, block.start)
            leadingCut = block.startIsCut ? block.start : nil
        }
        if let block = lines.tableBlock(containing: rangeEnd - 1) {
            end = max(end, text.markdownLineBounds(containing: block.contentsEnd).end)
            trailingCut = block.endIsCut ? block.contentsEnd : nil
        }
        let grown = NSRange(start, end - start)
        guard grown != range else {
            return WYSIWYGTableParseRange(range: range, leadingCut: leadingCut, trailingCut: trailingCut)
        }
        let ctx = MarkdownFenceScanner.contextRange(in: source, expanding: grown).clamped(toLength: text.length)
        let trailing = trailingCut.flatMap { text.markdownLineBounds(containing: $0).end == NSMaxRange(ctx) ? $0 : nil }
        return WYSIWYGTableParseRange(
            range: ctx,
            leadingCut: leadingCut == ctx.location ? leadingCut : nil,
            trailingCut: trailing
        )
    }
}

extension MarkdownSyntaxParser {
    /// Collects every `pipe_table` under `node` as a region in document coordinates.
    /// `fragmentBase` is the document offset of the fragment's first unit, when that is
    /// not the start of `parseRange`.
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
        case "paragraph", "inline", "fenced_code_block", "indented_code_block",
             "minus_metadata", "plus_metadata", "html_block": return
        default:
            let childNested = isNested || !(node.nodeType == "document" || node.nodeType == "section")
            node.forEachChild {
                appendTableRegions(
                    from: $0, fragment: fragment, parseRange: parseRange,
                    fragmentBase: fragmentBase, isNested: childNested, to: &regions
                )
            }
        }
    }

    func tableRegion(
        from table: Node, fragment: NSString, parseRange: WYSIWYGTableParseRange, base: Int, isNested: Bool
    ) -> WYSIWYGTableRegion {
        var rows: [MarkdownTableRowStructure?] = [], pipeOffsets: [[Int]] = []
        var firstLineStart: Int?, lastContentsEnd = 0
        table.forEachChild { row in
            guard let rowType = row.nodeType,
                  rowType == "pipe_table_header" || rowType == "pipe_table_delimiter_row" || rowType == "pipe_table_row"
            else { return }
            let bounds = fragment.markdownLineBounds(containing: nsRange(for: row).location)
            firstLineStart = firstLineStart ?? bounds.start
            lastContentsEnd = bounds.contentsEnd
            let line = fragment.substring(with: NSRange(bounds.start, bounds.contentsEnd - bounds.start))
            rows.append(MarkdownTableRowStructure(line: line, lineStart: base + bounds.start))
            var pipes: [Int] = []
            row.forEachChild { if $0.nodeType == "|" { pipes.append(nsRange(for: $0, offset: base).location) } }
            pipeOffsets.append(pipes)
        }
        let localStart = firstLineStart ?? nsRange(for: table).location
        let sourceRange = NSRange(base + localStart, max(0, lastContentsEnd - localStart))
        let isCut = sourceRange.location == parseRange.leadingCut || NSMaxRange(sourceRange) == parseRange.trailingCut
        return WYSIWYGTableRegion.make(
            sourceRange: sourceRange, sourceText: fragment.substring(with: NSRange(localStart, sourceRange.length)),
            rows: rows, parsedPipeOffsets: pipeOffsets, placement: isNested ? .nested : (isCut ? .truncated : .complete)
        )
    }
}

/// Line arithmetic over UTF-16 text where only `\n`, `\r` and `\r\n` end a line, as in the
/// tree-sitter Markdown grammar (`NSString.lineRange` also breaks at U+2028 and U+0085).
private struct MarkdownTableLineScanner {
    struct Block { let start: Int, contentsEnd: Int, startIsCut: Bool, endIsCut: Bool }
    let text: NSString

    /// The block of non-blank lines around the line starting at `lineStart`, when that line
    /// is not blank and the block holds a delimiter-shaped line; each direction stops after
    /// `WYSIWYGTableRegion.maximumSourceLength` units away from that line.
    func tableBlock(containing offset: Int) -> Block? {
        let limit = WYSIWYGTableRegion.maximumSourceLength, edge = text.markdownLineBounds(containing: offset)
        guard !isBlank(edge) else { return nil }
        var hasDelim = isDelimiterShaped(edge), start = edge.start, startIsCut = false
        while start > 0 {
            var term = start - 1
            if text.character(at: term) == 10, term > 0, text.character(at: term - 1) == 13 { term -= 1 }
            let prev = text.markdownLineBounds(containing: term)
            guard !isBlank(prev), !isInterrupter(prev, fences: false) else { break }
            guard edge.start - prev.start <= limit else {
                startIsCut = true
                break
            }
            hasDelim = hasDelim || isDelimiterShaped(prev)
            start = prev.start
        }
        var end = edge.contentsEnd, nextStart = edge.end, endIsCut = false
        while nextStart < text.length {
            let next = text.markdownLineBounds(containing: nextStart)
            guard !isBlank(next), !isInterrupter(next, fences: true) else { break }
            guard next.contentsEnd - edge.contentsEnd <= limit else {
                endIsCut = true
                break
            }
            hasDelim = hasDelim || isDelimiterShaped(next)
            end = next.contentsEnd
            nextStart = next.end
        }
        return hasDelim ? Block(start: start, contentsEnd: end, startIsCut: startIsCut, endIsCut: endIsCut) : nil
    }

    private func isBlank(_ line: LineBounds) -> Bool {
        (line.start ..< line.contentsEnd)
            .allSatisfy {
                let unit = text.character(at: $0)
                return unit == 32 || unit == 9
            }
    }

    private func isDelimiterShaped(_ line: LineBounds) -> Bool {
        var hasPipe = false, hasDash = false
        for idx in line.start ..< line.contentsEnd {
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
    private func isInterrupter(_ line: LineBounds, fences: Bool) -> Bool {
        var idx = line.start, spaces = 0
        while idx < line.contentsEnd, text.character(at: idx) == 32, spaces < 4 {
            idx += 1
            spaces += 1
        }
        guard spaces <= 3, idx < line.contentsEnd else { return false }
        let first = text.character(at: idx)
        if first == 0x3E { return true }
        var run = 0
        while idx + run < line.contentsEnd, text.character(at: idx + run) == first {
            run += 1
        }
        if first == 0x23 {
            let after = idx + run
            return (1 ... 6)
                .contains(run) &&
                (after == line.contentsEnd || text.character(at: after) == 32 || text.character(at: after) == 9)
        }
        return fences && (first == 0x60 || first == 0x7E) && run >= 3
    }
}
