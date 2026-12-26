import Foundation

private typealias Edit = MarkdownTextEditingSupport

/// One GFM pipe-table row: its unescaped pipes and its cells, in absolute UTF-16 offsets.
public struct MarkdownTableRowStructure: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable { case none, left, center, right }

    public struct Cell: Equatable, Sendable {
        public let rawRange: NSRange, contentRange: NSRange, trimmedText: String
        public init(rawRange: NSRange, contentRange: NSRange, trimmedText: String) {
            self.rawRange = rawRange; self.contentRange = contentRange; self.trimmedText = trimmedText
        }

        public var isDelimiter: Bool {
            MarkdownTableRowStructure.isDelimiterCell(trimmedText)
        }

        public var alignment: Alignment {
            let trimmed = trimmedText.trimmingCharacters(in: .whitespaces)
            return switch (trimmed.hasPrefix(":"), trimmed.hasSuffix(":")) {
            case (true, true): .center
            case (true, false): .left
            case (false, true): .right
            case (false, false): .none
            }
        }
    }

    public let lineRange: NSRange, pipeOffsets: [Int], hasLeadingPipe: Bool, hasTrailingPipe: Bool, cells: [Cell]

    public init?(line: String, lineStart: Int) {
        guard lineStart >= 0, let layout = Layout(line),
              layout.storage.length <= Int.max - lineStart else { return nil }
        lineRange = NSRange(lineStart, layout.storage.length); pipeOffsets = layout.pipes.map { $0 + lineStart }
        hasLeadingPipe = layout.leading; hasTrailingPipe = layout.trailing; cells = layout.cells(at: lineStart)
    }

    public var isDelimiterRow: Bool {
        !cells.isEmpty && cells.allSatisfy(\.isDelimiter)
    }

    static func isDelimiterCell(_ text: String) -> Bool {
        var body = text.trimmingCharacters(in: .whitespaces)[...]
        if body.first == ":" { body.removeFirst() }
        if body.last == ":" { body.removeLast() }
        return !body.isEmpty && body.allSatisfy { $0 == "-" }
    }

    struct Layout {
        let storage: NSString, pipes: [Int], leading: Bool, trailing: Bool, count: Int

        init?(_ line: String) {
            guard line.utf8.contains(124) else { return nil }
            var pipes: [Int] = [], escaped = false, firstContent: Int?, lastContent: Int?
            for (idx, unit) in line.utf16.enumerated() {
                if unit == 124, !escaped { pipes.append(idx) }
                if unit != 32, unit != 9 { if firstContent == nil { firstContent = idx }; lastContent = idx }
                escaped = unit == 92 && !escaped
            }
            guard !pipes.isEmpty else { return nil }
            leading = pipes.first == firstContent; trailing = pipes.last == lastContent
            count = pipes.count + 1 - (leading ? 1 : 0) - (trailing ? 1 : 0)
            guard count > 0 else { return nil }
            self.pipes = pipes; storage = line as NSString
        }

        var isDelimiterRow: Bool {
            (0 ..< count)
                .allSatisfy { MarkdownTableRowStructure.isDelimiterCell(storage.substring(with: rawRange(of: $0))) }
        }

        func cells(at lineStart: Int) -> [Cell] {
            (0 ..< count).map { col in
                let raw = rawRange(of: col)
                return Cell(
                    rawRange: NSRange(lineStart + raw.location, raw.length),
                    contentRange: contentRange(of: col, at: lineStart),
                    trimmedText: storage.substring(with: raw).trimmingCharacters(in: .whitespaces)
                )
            }
        }

        func contentRange(of col: Int, at lineStart: Int) -> NSRange {
            let raw = rawRange(of: col)
            var start = raw.location, end = NSMaxRange(raw)
            while start < end, storage.character(at: start) == 32 || storage.character(at: start) == 9 {
                start += 1
            }
            while end > start, storage.character(at: end - 1) == 32 || storage.character(at: end - 1) == 9 {
                end -= 1
            }
            if start == end, raw.length > 0 { start = raw.location; end = raw.location + 1 }
            return NSRange(lineStart + start, max(0, end - start))
        }

        private func rawRange(of col: Int) -> NSRange {
            let boundary = col + (leading ? 1 : 0)
            let start = boundary == 0 ? 0 : pipes[boundary - 1] + 1
            return NSRange(start, (boundary == pipes.count ? storage.length : pipes[boundary]) - start)
        }
    }
}

enum TableEditing {
    private static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100 ... 0x115F, 0x2329 ... 0x232A, 0x2E80 ... 0x303E, 0x3040 ... 0xA4CF, 0xAC00 ... 0xD7A3,
        0xF900 ... 0xFAFF, 0xFE10 ... 0xFE19, 0xFE30 ... 0xFE6F, 0xFF00 ... 0xFF60, 0xFFE0 ... 0xFFE6,
        0x20000 ... 0x3FFFD,
    ]

    static func format(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .format) else { return nil }
        let formatted = block.formattedText()
        guard formatted != block.storage.substring(with: block.range) else { return nil }
        return MarkdownEditResult(
            block.range, formatted, sel: NSRange(
                min(selection.location, block.range.location + (formatted as NSString).length),
                0
            )
        )
    }

    static func handleTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .navigation) else { return nil }
        let target = block.adjacentCell(at: selection.location, backwards: backwards)
        let toList = (target == nil && NSMaxRange(selection) > block.current.line.fullEndLocation)
            || NSMaxRange(selection) > NSMaxRange(block.range)
        if toList,
           let indent = ListEditing.handleTab(in: text, selection: selection, backwards: backwards) { return indent }
        return MarkdownEditResult(NSRange(selection.location, 0), "", sel: target ?? selection)
    }

    static func handleEnter(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length == 0,
              let block = TableBlock(containing: selection.location, in: text, for: .insertRow),
              block.current.line.range != block.delimiter.range else { return nil }
        let inHeader = block.current.line.range.location < block.delimiter.range.location
        let ins = inHeader ? block.delimiter.endLocation : selection.location
        let nl = Edit.insertedLineTerminator(on: inHeader ? block.delimiter : block.current.line, in: text)
        return MarkdownEditResult(
            ins, 0, "\(nl)|" + String(repeating: "  |", count: block.headerColumnCount),
            sel: ins + (nl as NSString).length + 2, 1
        )
    }

    static func displayWidth(of string: String) -> Int {
        string.reduce(0) { total, ch in
            let scalars = ch.unicodeScalars
            guard let first = scalars.first else { return total }
            if scalars.count == 1, first.value >= 0x20, first.value < 0x7F { return total + 1 }
            if first.properties.isEmojiPresentation || scalars
                .contains(where: { $0.value == 0xFE0F || $0.value == 0x200D })
            {
                return total + 2
            }
            if [.nonspacingMark, .enclosingMark, .format, .control]
                .contains(first.properties.generalCategory) { return total }
            return total + (wideRanges.contains { $0.contains(first.value) } ? 2 : 1)
        }
    }
}

private struct TableBlock {
    enum Purpose { case format, navigation, insertRow }
    let rows: ArraySlice<TableRow>, current: TableRow, delimiter: MarkdownLine
    let headerColumnCount: Int, storage: NSString, range: NSRange

    init?(containing location: Int, in text: String, for purpose: Purpose) {
        storage = text as NSString
        let line = Edit.line(containing: location, in: storage)
        guard let current = TableRow(line: line), purpose != .insertRow || current.isAtEnd(location),
              MarkdownFenceScanner.openFence(in: text, before: line.range.location, indentation: .anyWhitespace) == nil
        else { return nil }
        self.current = current
        var collected = Self.collectPrecedingRows(from: current, in: storage, purpose: purpose)
        let curIdx = collected.count - 1
        var cur = line
        while cur.fullEndLocation < storage.length, purpose != .navigation || collected.count - curIdx <= 2 {
            cur = Edit.line(containing: cur.fullEndLocation, in: storage)
            guard let row = TableRow(line: cur) else { break }
            collected.append(row)
        }
        guard let delimIdx = collected.indices.dropFirst().first(where: {
            collected[$0].layout.count == collected[$0 - 1].layout.count && collected[$0].isDelimiter
        }), curIdx >= delimIdx - 1 else { return nil }
        let startIdx = purpose == .navigation ? max(delimIdx - 1, curIdx - 3) : delimIdx - 1
        rows = collected[startIdx...]; delimiter = collected[delimIdx].line
        headerColumnCount = collected[delimIdx].layout.count
        let start = collected[startIdx].line.range.location
        range = NSRange(start, collected[collected.count - 1].line.endLocation - start)
    }

    private static func collectPrecedingRows(from current: TableRow, in storage: NSString,
                                             purpose: Purpose) -> [TableRow]
    {
        var collected = [current], before = current.line.range.location
        var nextProbe = purpose == .navigation ? 8 : Int.max
        while before > 0 {
            var delimWidth: Int?
            if collected.count == nextProbe, let next = collected.last {
                if next.isDelimiter {
                    delimWidth = next.layout.count; nextProbe = collected.count * 2
                } else {
                    let earlier = skipBodyRows(before: before, in: storage)
                    nextProbe = before - earlier < 64 ? collected.count * 2 : collected.count + 1
                    before = earlier
                }
            }
            guard before > 0, let row = TableRow(line: Edit.line(containing: before - 1, in: storage)) else { break }
            collected.append(row)
            if row.layout.count == delimWidth { break }
            before = row.line.range.location
        }
        return collected.reversed()
    }

    private static func skipBodyRows(before location: Int, in storage: NSString) -> Int {
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: 4096) { buf in
            var before = location
            chunks: while before > 0 {
                let count = min(before, buf.count), base = before - count
                storage.getCharacters(buf.baseAddress!, range: NSRange(base, count))
                var row = count
                while row > 0 {
                    var end = row - 1
                    if buf[end] == 10, end > 0, buf[end - 1] == 13 { end -= 1 }
                    var start = end
                    while start > 0, buf[start - 1] != 10, buf[start - 1] != 13 {
                        start -= 1
                    }
                    if start == 0, base > 0 {
                        if row < count { break }
                        guard let first = buf[..<end].firstIndex(where: { $0 != 92 }),
                              TableRow.isKnownBody(buf[(first + 1) ..< end]) else { return before }
                        before = Edit.lineStart(before: base, in: storage)
                        continue chunks
                    }
                    guard TableRow.isKnownBody(buf[start ..< end]) else { return base + row }
                    row = start
                }
                before = base + row
            }
            return before
        }
    }

    func adjacentCell(at caret: Int, backwards: Bool) -> NSRange? {
        var following: NSRange?, found = false
        for row in rows.reversed() where row.line.range != delimiter.range {
            for col in (0 ..< row.layout.count).reversed() {
                let cell = row.layout.contentRange(of: col, at: row.line.range.location)
                if found { return cell }
                if cell.location <= caret {
                    if !backwards { return following }
                    found = true
                }
                following = cell
            }
        }
        return nil
    }

    func formattedText() -> String {
        let cellsByRow = rows.map { $0.layout.cells(at: $0.line.range.location) }
        var widths = Array(repeating: 3, count: rows.lazy.map(\.layout.count).max() ?? 0)
        for (row, cells) in zip(rows, cellsByRow) where row.line.range != delimiter.range {
            for (col, cell) in cells.enumerated() {
                widths[col] = max(
                    widths[col],
                    TableEditing.displayWidth(of: cell.trimmedText)
                )
            }
        }
        return zip(rows, cellsByRow).map { row, srcCells -> String in
            let cells = (0 ..< widths.count).map { col -> String in
                let cell = col < srcCells.count ? srcCells[col] : nil
                if row.line.range == delimiter.range {
                    return switch cell?.alignment ?? .none {
                    case .none: String(repeating: "-", count: widths[col])
                    case .left: ":" + String(repeating: "-", count: max(2, widths[col] - 1))
                    case .right: String(repeating: "-", count: max(2, widths[col] - 1)) + ":"
                    case .center: ":" + String(repeating: "-", count: max(1, widths[col] - 2)) + ":"
                    }
                }
                let txt = cell?.trimmedText ?? ""
                return txt + String(repeating: " ", count: max(0, widths[col] - TableEditing.displayWidth(of: txt)))
            }
            let suffix = row.line.endLocation < NSMaxRange(range) ? storage
                .substring(with: row.line.terminatorRange) : ""
            return "| " + cells.joined(separator: " | ") + " |" + suffix
        }.joined()
    }
}

private struct TableRow {
    private static let whitespaces = CharacterSet.whitespaces
    let line: MarkdownLine, layout: MarkdownTableRowStructure.Layout
    var isDelimiter: Bool {
        line.text.utf8.contains(45) && layout.isDelimiterRow
    }

    init?(line: MarkdownLine) {
        guard let layout = MarkdownTableRowStructure.Layout(line.text) else { return nil }
        self.line = line; self.layout = layout
    }

    static func isKnownBody(_ units: Slice<UnsafeMutableBufferPointer<unichar>>) -> Bool {
        var hasPipe = false, hasText = false, hasDash = false, escaped = false
        for unit in units {
            if unit == 124, !escaped {
                if hasPipe, !hasDash { return true }
                hasPipe = true; hasDash = false
            } else if unit == 45 {
                hasDash = true
            } else if unit != 9, unit != 32, unit != 58,
                      unit < 128 || unit > 0x3000 || Unicode.Scalar(unit).map({ !whitespaces.contains($0) }) == true
            { hasText = true }
            if hasPipe, hasText { return true }
            escaped = unit == 92 && !escaped
        }
        return false
    }

    func isAtEnd(_ loc: Int) -> Bool {
        var end = layout.storage.length
        while end > 0,
              layout.storage.character(at: end - 1) == 32 || layout.storage.character(at: end - 1) == 9
        {
            end -= 1
        }
        return loc == line.range.location + end
    }
}
