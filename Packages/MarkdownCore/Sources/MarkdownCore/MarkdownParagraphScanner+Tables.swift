import Foundation

extension MarkdownParagraphScanner {
    /// The cell count of a GFM delimiter row: cells of `:?-+:?` between optional outer
    /// `|`s, with a `|` or `:` somewhere; `nil` for any other line.
    func delimiterRowCellCount(from start: Int, to end: Int) -> Int? {
        let row = units[start ..< end]
        guard row.contains(MarkdownUnit.pipe) || row.contains(MarkdownUnit.colon) else { return nil }
        let cells = Self.tableCells(row)
        let isDelimiterRow = !cells.isEmpty && cells.allSatisfy { cell in
            var content = cell.drop(while: MarkdownUnit.isSpaceOrTab)
            while let last = content.last, MarkdownUnit.isSpaceOrTab(last) {
                content = content.dropLast()
            }
            if content.first == MarkdownUnit.colon { content = content.dropFirst() }
            if content.last == MarkdownUnit.colon { content = content.dropLast() }
            return !content.isEmpty && content.allSatisfy { $0 == MarkdownUnit.dash }
        }
        return isDelimiterRow ? cells.count : nil
    }

    /// Only `|`, `:`, `-` and whitespace, with a `-` and a `|` or `:`: a row a delimiter
    /// row may be read from.
    func looksLikeDelimiterRow(from start: Int, to end: Int) -> Bool {
        let row = units[start ..< end]
        let allowed: Set<UInt16> = [
            MarkdownUnit.pipe,
            MarkdownUnit.colon,
            MarkdownUnit.dash,
            MarkdownUnit.space,
            MarkdownUnit.tab,
        ]
        return row.allSatisfy(allowed.contains) && row.contains(MarkdownUnit.dash)
            && (row.contains(MarkdownUnit.pipe) || row.contains(MarkdownUnit.colon))
    }

    /// The cells of a table header row: split at each `|` not escaped by a backslash,
    /// code spans included, without empty outer cells. `nil` for a row with no text.
    func tableRowCellCount(from start: Int, to end: Int, appendingBackslash: Bool = false) -> Int? {
        var pipes: [Int] = []
        var index = start
        while index < end {
            if units[index] == MarkdownUnit.backslash {
                index += 2
                continue
            }
            if units[index] == MarkdownUnit.pipe {
                pipes.append(index)
            }
            index += 1
        }
        var trimmedEnd = end
        while trimmedEnd > start, MarkdownUnit.isSpaceOrTab(units[trimmedEnd - 1]) {
            trimmedEnd -= 1
        }
        guard trimmedEnd > start else { return nil }
        var count = pipes.count + 1
        if pipes.first == start {
            count -= 1
        }
        // Adding a hard break marker after an outer pipe makes it an internal separator.
        if !appendingBackslash, let last = pipes.last, last == trimmedEnd - 1, last != start || pipes.count > 1 {
            count -= 1
        }
        return count > 0 ? count : nil
    }

    /// A row's cells between `|`s, without the empty ones outside its first and last `|`.
    private static func tableCells(_ row: ArraySlice<UInt16>) -> [ArraySlice<UInt16>] {
        var cells = row.split(separator: MarkdownUnit.pipe, omittingEmptySubsequences: false)
        if cells.first?.allSatisfy(MarkdownUnit.isSpaceOrTab) == true {
            cells.removeFirst()
        }
        if cells.last?.allSatisfy(MarkdownUnit.isSpaceOrTab) == true {
            cells.removeLast()
        }
        return cells
    }
}
