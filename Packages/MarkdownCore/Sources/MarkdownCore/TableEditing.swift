import Foundation

private typealias Edit = MarkdownTextEditingSupport

/// One GFM pipe-table row: its unescaped pipes and its cells, in absolute UTF-16 offsets.
public struct MarkdownTableRowStructure: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable { case none, left, center, right }

    public struct Cell: Equatable, Sendable {
        public let rawRange: NSRange
        public let contentRange: NSRange
        public let trimmedText: String

        public init(rawRange: NSRange, contentRange: NSRange, trimmedText: String) {
            self.rawRange = rawRange
            self.contentRange = contentRange
            self.trimmedText = trimmedText
        }

        public var isDelimiter: Bool {
            MarkdownTableRowStructure.isDelimiterCell(trimmedText)
        }

        public var alignment: Alignment {
            MarkdownTableRowStructure.alignment(ofDelimiterCell: trimmedText)
        }
    }

    public let lineRange: NSRange
    public let pipeOffsets: [Int]
    public let hasLeadingPipe: Bool
    public let hasTrailingPipe: Bool
    public let cells: [Cell]

    public init?(line: String, lineStart: Int) {
        guard lineStart >= 0, let layout = Layout(line),
              layout.storage.length <= Int.max - lineStart else { return nil }
        lineRange = NSRange(location: lineStart, length: layout.storage.length)
        pipeOffsets = layout.pipes.map { $0 + lineStart }
        hasLeadingPipe = layout.leading
        hasTrailingPipe = layout.trailing
        cells = layout.cells(at: lineStart)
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

    static func alignment(ofDelimiterCell text: String) -> Alignment {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return switch (trimmed.hasPrefix(":"), trimmed.hasSuffix(":")) {
        case (true, true): .center
        case (true, false): .left
        case (false, true): .right
        case (false, false): .none
        }
    }

    struct Layout {
        let storage: NSString
        let pipes: [Int]
        let leading: Bool
        let trailing: Bool
        let count: Int

        init?(_ line: String) {
            guard line.utf8.contains(124) else { return nil }
            var pipes: [Int] = []
            var escaped = false
            var firstContent: Int?
            var lastContent: Int?
            for (index, unit) in line.utf16.enumerated() {
                if unit == 124, !escaped { pipes.append(index) }
                if unit != 32, unit != 9 {
                    if firstContent == nil { firstContent = index }
                    lastContent = index
                }
                escaped = unit == 92 && !escaped
            }
            guard !pipes.isEmpty else { return nil }
            leading = pipes.first == firstContent
            trailing = pipes.last == lastContent
            count = pipes.count + 1 - (leading ? 1 : 0) - (trailing ? 1 : 0)
            guard count > 0 else { return nil }
            self.pipes = pipes
            storage = line as NSString
        }

        var isDelimiterRow: Bool {
            (0 ..< count).allSatisfy {
                MarkdownTableRowStructure.isDelimiterCell(storage.substring(with: rawRange(of: $0)))
            }
        }

        func cells(at lineStart: Int) -> [Cell] {
            (0 ..< count).map { col in
                let raw = rawRange(of: col)
                return Cell(
                    rawRange: NSRange(location: lineStart + raw.location, length: raw.length),
                    contentRange: contentRange(of: col, at: lineStart),
                    trimmedText: Edit.trimSpaces(storage.substring(with: raw))
                )
            }
        }

        func contentRange(of column: Int, at lineStart: Int) -> NSRange {
            let raw = rawRange(of: column)
            var start = raw.location
            var end = NSMaxRange(raw)
            while start < end, storage.character(at: start) == 32 || storage.character(at: start) == 9 {
                start += 1
            }
            while end > start, storage.character(at: end - 1) == 32 || storage.character(at: end - 1) == 9 {
                end -= 1
            }
            if start == end, raw.length > 0 {
                start = raw.location
                end = raw.location + 1
            }
            return NSRange(location: lineStart + start, length: max(0, end - start))
        }

        private func rawRange(of column: Int) -> NSRange {
            let boundary = column + (leading ? 1 : 0)
            let start = boundary == 0 ? 0 : pipes[boundary - 1] + 1
            let end = boundary == pipes.count ? storage.length : pipes[boundary]
            return NSRange(location: start, length: end - start)
        }
    }
}

enum TableEditing {
    static func format(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .format) else { return nil }
        let formatted = block.formattedText()
        guard formatted != block.storage.substring(with: block.range) else { return nil }
        let caret = min(selection.location, block.range.location + Edit.utf16Length(formatted))
        return Edit.replacement(range: block.range, string: formatted, selection: NSRange(location: caret, length: 0))
    }

    static func handleTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .navigation) else { return nil }
        let target = block.adjacentCell(at: selection.location, backwards: backwards)
        let passesToList = (target == nil && NSMaxRange(selection) > block.current.line.fullEndLocation)
            || NSMaxRange(selection) > NSMaxRange(block.range)
        if passesToList, let indent = ListEditing.handleTab(in: text, selection: selection, backwards: backwards) {
            return indent
        }
        return Edit.replacement(
            range: NSRange(location: selection.location, length: 0), string: "", selection: target ?? selection
        )
    }

    static func handleEnter(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length == 0,
              let block = TableBlock(containing: selection.location, in: text, for: .insertRow),
              block.current.line.range != block.delimiter.range else { return nil }
        let inHeader = block.current.line.range.location < block.delimiter.range.location
        let insertion = inHeader ? block.delimiter.endLocation : selection.location
        let newline = Edit.insertedLineTerminator(on: inHeader ? block.delimiter : block.current.line, in: text)
        let rowText = "|" + String(repeating: "  |", count: block.headerColumnCount)
        let caret = insertion + Edit.utf16Length(newline) + 2
        return Edit.replacement(
            range: NSRange(location: insertion, length: 0), string: "\(newline)\(rowText)",
            selection: NSRange(location: caret, length: 1)
        )
    }

    static func displayWidth(of string: String) -> Int {
        string.reduce(0) { $0 + graphemeWidth($1) }
    }

    private static func graphemeWidth(_ character: Character) -> Int {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return 0 }
        if scalars.count == 1, first.value >= 0x20, first.value < 0x7F { return 1 }
        if first.properties.isEmojiPresentation || scalars
            .contains(where: { $0.value == 0xFE0F || $0.value == 0x200D })
        {
            return 2
        }
        switch first.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format, .control: return 0
        default: return wideRanges.contains { $0.contains(first.value) } ? 2 : 1
        }
    }

    private static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100 ... 0x115F, 0x2329 ... 0x232A, 0x2E80 ... 0x303E, 0x3040 ... 0xA4CF, 0xAC00 ... 0xD7A3,
        0xF900 ... 0xFAFF, 0xFE10 ... 0xFE19, 0xFE30 ... 0xFE6F, 0xFF00 ... 0xFF60, 0xFFE0 ... 0xFFE6,
        0x20000 ... 0x3FFFD,
    ]
}

private struct TableBlock {
    enum Purpose { case format, navigation, insertRow }

    let rows: ArraySlice<TableRow>
    let current: TableRow
    let delimiter: MarkdownLine
    let headerColumnCount: Int
    let storage: NSString
    let range: NSRange

    var columnCount: Int {
        rows.lazy.map(\.layout.count).max() ?? 0
    }

    init?(containing location: Int, in text: String, for purpose: Purpose) {
        storage = text as NSString
        let line = Edit.line(containing: location, in: storage)
        guard let current = TableRow(line: line), purpose != .insertRow || current.isAtEnd(location) else { return nil }
        guard MarkdownFenceScanner.openFence(in: text, before: line.range.location, indentation: .anyWhitespace) == nil
        else { return nil }
        self.current = current
        var collected = Self.collectPrecedingRows(from: current, in: storage, purpose: purpose)
        let currentIndex = collected.count - 1
        var cursor = line
        while cursor.fullEndLocation < storage.length, purpose != .navigation || collected.count - currentIndex <= 2 {
            cursor = Edit.line(containing: cursor.fullEndLocation, in: storage)
            guard let row = TableRow(line: cursor) else { break }
            collected.append(row)
        }
        guard let delimiterIndex = collected.indices.dropFirst().first(where: { idx in
            collected[idx].layout.count == collected[idx - 1].layout.count && collected[idx].isDelimiter
        }) else { return nil }
        let headerIndex = delimiterIndex - 1
        guard currentIndex >= headerIndex else { return nil }
        let startIndex = purpose == .navigation ? max(headerIndex, currentIndex - 3) : headerIndex
        rows = collected[startIndex...]
        delimiter = collected[delimiterIndex].line
        headerColumnCount = collected[delimiterIndex].layout.count
        let start = collected[startIndex].line.range.location
        range = NSRange(location: start, length: collected[collected.count - 1].line.endLocation - start)
    }

    private static func collectPrecedingRows(
        from current: TableRow, in storage: NSString, purpose: Purpose
    ) -> [TableRow] {
        var collected = [current]
        var before = current.line.range.location
        var nextProbe = purpose == .navigation ? 8 : Int.max
        while before > 0 {
            var delimiterWidth: Int?
            if collected.count == nextProbe, let next = collected.last {
                if next.isDelimiter {
                    delimiterWidth = next.layout.count
                    nextProbe = collected.count * 2
                } else {
                    let earlier = skipBodyRows(before: before, in: storage)
                    nextProbe = before - earlier < 64 ? collected.count * 2 : collected.count + 1
                    before = earlier
                }
            }
            guard let previous = Edit.line(before: before, in: storage),
                  let row = TableRow(line: previous) else { break }
            collected.append(row)
            if row.layout.count == delimiterWidth { break }
            before = previous.range.location
        }
        return collected.reversed()
    }

    private static func skipBodyRows(before location: Int, in storage: NSString) -> Int {
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: 4096) { buffer in
            var before = location
            chunks: while before > 0 {
                let count = min(before, buffer.count)
                let base = before - count
                storage.getCharacters(buffer.baseAddress!, range: NSRange(location: base, length: count))
                var row = count
                while row > 0 {
                    var end = row - 1
                    if buffer[end] == 10, end > 0, buffer[end - 1] == 13 { end -= 1 }
                    var start = end
                    while start > 0, buffer[start - 1] != 10, buffer[start - 1] != 13 {
                        start -= 1
                    }
                    if start == 0, base > 0 {
                        if row < count { break }
                        guard let first = buffer[..<end].firstIndex(where: { $0 != 92 }),
                              TableRow.isKnownBody(buffer[(first + 1) ..< end]) else { return before }
                        before = Edit.lineStart(before: base, in: storage)
                        continue chunks
                    }
                    guard TableRow.isKnownBody(buffer[start ..< end]) else { return base + row }
                    row = start
                }
                before = base + row
            }
            return before
        }
    }

    func adjacentCell(at caret: Int, backwards: Bool) -> NSRange? {
        var following: NSRange?
        var foundCurrent = false
        for row in rows.reversed() where row.line.range != delimiter.range {
            for col in (0 ..< row.layout.count).reversed() {
                let cell = row.layout.contentRange(of: col, at: row.line.range.location)
                if foundCurrent { return cell }
                if cell.location <= caret {
                    if !backwards { return following }
                    foundCurrent = true
                }
                following = cell
            }
        }
        return nil
    }

    func formattedText() -> String {
        let cellsByRow = rows.map(\.cells)
        var widths = Array(repeating: 3, count: columnCount)
        for (row, cells) in zip(rows, cellsByRow) where row.line.range != delimiter.range {
            for (col, cell) in cells.enumerated() {
                widths[col] = max(widths[col], TableEditing.displayWidth(of: cell.trimmedText))
            }
        }
        var formatted = ""
        for (row, sourceCells) in zip(rows, cellsByRow) {
            let cells = (0 ..< widths.count).map { col -> String in
                let cell = col < sourceCells.count ? sourceCells[col] : nil
                if row.line.range == delimiter.range {
                    return separatorText(for: cell?.alignment ?? .none, width: widths[col])
                }
                let text = cell?.trimmedText ?? ""
                return text + String(repeating: " ", count: max(0, widths[col] - TableEditing.displayWidth(of: text)))
            }
            formatted += "| " + cells.joined(separator: " | ") + " |"
            if row.line
                .endLocation < NSMaxRange(range) { formatted += storage.substring(with: row.line.terminatorRange) }
        }
        return formatted
    }

    private func separatorText(for alignment: MarkdownTableRowStructure.Alignment, width: Int) -> String {
        switch alignment {
        case .none: String(repeating: "-", count: width)
        case .left: ":" + String(repeating: "-", count: max(2, width - 1))
        case .right: String(repeating: "-", count: max(2, width - 1)) + ":"
        case .center: ":" + String(repeating: "-", count: max(1, width - 2)) + ":"
        }
    }
}

private struct TableRow {
    private static let whitespaces = CharacterSet.whitespaces
    let line: MarkdownLine
    let layout: MarkdownTableRowStructure.Layout

    var cells: [MarkdownTableRowStructure.Cell] {
        layout.cells(at: line.range.location)
    }

    var isDelimiter: Bool {
        line.text.utf8.contains(45) && layout.isDelimiterRow
    }

    init?(line: MarkdownLine) {
        guard let layout = MarkdownTableRowStructure.Layout(line.text) else { return nil }
        self.line = line
        self.layout = layout
    }

    static func isKnownBody(_ units: Slice<UnsafeMutableBufferPointer<unichar>>) -> Bool {
        var hasPipe = false; var hasText = false; var hasDash = false; var escaped = false
        for unit in units {
            if unit == 124, !escaped {
                if hasPipe, !hasDash { return true }
                hasPipe = true; hasDash = false
            } else if unit == 45 {
                hasDash = true
            } else if unit != 9, unit != 32, unit != 58 {
                if unit < 128 || unit > 0x3000 || Unicode.Scalar(unit).map({ !whitespaces.contains($0) }) == true {
                    hasText = true
                }
            }
            if hasPipe, hasText { return true }
            escaped = unit == 92 && !escaped
        }
        return false
    }

    func isAtEnd(_ location: Int) -> Bool {
        var end = layout.storage.length
        while end > 0, layout.storage.character(at: end - 1) == 32 || layout.storage.character(at: end - 1) == 9 {
            end -= 1
        }
        return location == line.range.location + end
    }
}
