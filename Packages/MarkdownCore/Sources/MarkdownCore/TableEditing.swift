import Foundation

enum TableEditing {
    static func format(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .format) else { return nil }

        let formatted = block.formattedText()
        guard formatted != block.storage.substring(with: block.range) else { return nil }

        let formattedStorage = formatted as NSString
        var caret = min(selection.location - block.range.location, formattedStorage.length)
        if !formattedStorage.isScalarBoundary(at: caret) { caret += 1 }
        return MarkdownTextEditingSupport.replacement(
            range: block.range,
            string: formatted,
            selection: NSRange(location: block.range.location + caret, length: 0)
        )
    }

    static func handleTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .navigation) else { return nil }
        let target = block.adjacentCell(at: selection.location, backwards: backwards)
        if target == nil, NSMaxRange(selection) > block.current.line.fullEndLocation,
           let indentation = ListEditing.handleTab(in: text, selection: selection, backwards: backwards)
        {
            return indentation
        }
        // Declining a boundary key lets native input overwrite the selected text.
        return MarkdownTextEditingSupport.replacement(
            range: NSRange(location: selection.location, length: 0),
            string: "",
            selection: target ?? selection
        )
    }

    static func handleEnter(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length == 0,
              let block = TableBlock(containing: selection.location, in: text, for: .insertRow) else { return nil }
        let row = block.current.line
        guard row.range != block.delimiter.range,
              // A table inside fenced code, such as a Markdown example, is code: Enter
              // there is a plain newline.
              MarkdownFenceScanner.openFence(
                  in: text,
                  before: row.range.location,
                  indentation: .anyWhitespace
              ) == nil
        else { return nil }

        let inHeader = row.range.location < block.delimiter.range.location
        let insertion = inHeader ? block.delimiter.endLocation : selection.location
        let newline = MarkdownTextEditingSupport.insertedLineTerminator(on: inHeader ? block.delimiter : row, in: text)
        let rowText = "|" + String(repeating: "  |", count: block.columnCount)
        let replacement = "\(newline)\(rowText)"
        return MarkdownTextEditingSupport.replacement(
            range: NSRange(location: insertion, length: 0),
            string: replacement,
            // The first cell's second space, between its padding spaces.
            selection: NSRange(
                location: insertion + MarkdownTextEditingSupport.utf16Length(newline) + 2,
                length: 1
            )
        )
    }
}

private struct TableBlock {
    enum Purpose { case format, navigation, insertRow }

    let rows: ArraySlice<TableRow>
    let current: TableRow
    let delimiter: MarkdownLine
    let storage: NSString
    let range: NSRange

    var columnCount: Int {
        rows.lazy.map(\.layout.count).max() ?? 0
    }

    init?(containing location: Int, in text: String, for purpose: Purpose) {
        storage = text as NSString
        let line = MarkdownTextEditingSupport.line(containing: location, in: storage)
        guard let current = TableRow(line: line), purpose != .insertRow || current.isAtEnd(location) else { return nil }
        self.current = current
        var collected = [current]
        var before = line.range.location
        var nextProbe = purpose == .navigation ? 8 : Int.max
        while before > 0 {
            var delimiterWidth: Int?
            if collected.count == nextProbe, let next = collected.last {
                if next.isDelimiter {
                    delimiterWidth = next.layout.count
                    nextProbe = collected.count * 2
                } else {
                    let earlier = Self.skipBodyRows(before: before, in: storage)
                    nextProbe = before - earlier < 64 ? collected.count * 2 : collected.count + 1
                    before = earlier
                }
            }
            guard let previous = MarkdownTextEditingSupport.line(before: before, in: storage),
                  let row = TableRow(line: previous) else { break }
            collected.append(row)
            if row.layout.count == delimiterWidth { break }
            before = previous.range.location
        }
        collected.reverse()
        let currentIndex = collected.count - 1
        var cursor = line
        while cursor.fullEndLocation < storage.length, purpose != .navigation || collected.count - currentIndex <= 2 {
            cursor = MarkdownTextEditingSupport.line(containing: cursor.fullEndLocation, in: storage)
            guard let row = TableRow(line: cursor) else { break }
            collected.append(row)
        }

        // GFM starts a table at its header row, the line directly above the first
        // delimiter row. Earlier lines that merely contain `|` are paragraph text: they
        // are neither part of the block nor a place the table helpers act from.
        guard let delimiterIndex = collected.indices.dropFirst().first(where: { index in
            let header = collected[index - 1]
            let delimiter = collected[index]
            return delimiter.layout.count == header.layout.count && delimiter.isDelimiter
        }) else { return nil }
        let headerIndex = delimiterIndex - 1
        guard currentIndex >= headerIndex else { return nil }
        let startIndex = purpose == .navigation ? max(headerIndex, currentIndex - 3) : headerIndex
        rows = collected[startIndex...]
        delimiter = collected[delimiterIndex].line
        let start = collected[startIndex].line.range.location
        let last = collected[collected.count - 1]
        range = NSRange(location: start, length: last.line.endLocation - start)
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
                        before = MarkdownTextEditingSupport.lineStart(before: base, in: storage)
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
            for column in (0 ..< row.layout.count).reversed() {
                let cell = row.layout.contentRange(of: column, at: row.line.range.location)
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
            for (column, cell) in cells.enumerated() {
                widths[column] = max(widths[column], displayWidth(of: cell.trimmedText))
            }
        }
        var formatted = ""
        for (row, sourceCells) in zip(rows, cellsByRow) {
            let cells = (0 ..< widths.count).map { column -> String in
                let cell = column < sourceCells.count ? sourceCells[column] : nil
                if row.line.range == delimiter.range {
                    return separatorText(for: cell?.alignment ?? .none, width: widths[column])
                }
                return pad(cell?.trimmedText ?? "", toDisplayWidth: widths[column])
            }
            formatted += "| " + cells.joined(separator: " | ") + " |"
            if row.line.endLocation < NSMaxRange(range) {
                formatted += storage.substring(with: row.line.terminatorRange)
            }
        }
        return formatted
    }

    private func pad(_ string: String, toDisplayWidth width: Int) -> String {
        let padding = max(0, width - displayWidth(of: string))
        return string + String(repeating: " ", count: padding)
    }

    private func displayWidth(of string: String) -> Int {
        MonospaceDisplayWidth.cells(in: string)
    }

    private func separatorText(for alignment: MarkdownTableRowStructure.Alignment, width: Int) -> String {
        switch alignment {
        case .none:
            String(repeating: "-", count: width)
        case .left:
            ":" + String(repeating: "-", count: max(2, width - 1))
        case .right:
            String(repeating: "-", count: max(2, width - 1)) + ":"
        case .center:
            ":" + String(repeating: "-", count: max(1, width - 2)) + ":"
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

    static func isKnownBody(_ units: Slice<UnsafeMutableBufferPointer<unichar>>) -> Bool {
        var hasPipe = false
        var hasText = false
        var hasDash = false
        var escaped = false
        for unit in units {
            switch unit {
            case 124 where !escaped:
                if hasPipe, !hasDash { return true }
                hasPipe = true
                hasDash = false
            case 45: hasDash = true
            case 9, 32, 58: break
            // U+3000 is the last Foundation whitespace. Even a partial
            // surrogate pair in a scan chunk rules out a delimiter cell.
            case 128 ... 0x3000:
                if !hasText, let scalar = Unicode.Scalar(unit) {
                    hasText = !whitespaces.contains(scalar)
                }
            default:
                hasText = true
            }
            if hasPipe, hasText { return true }
            escaped = unit == 92 && !escaped
        }
        return false
    }

    init?(line: MarkdownLine) {
        // One definition of cell boundaries, shared with WYSIWYG table presentation.
        guard let layout = MarkdownTableRowStructure.Layout(line.text) else { return nil }
        self.line = line
        self.layout = layout
    }

    func isAtEnd(_ location: Int) -> Bool {
        let storage = layout.storage
        var end = storage.length
        while end > 0 {
            let unit = storage.character(at: end - 1)
            if unit == 32 || unit == 9 {
                end -= 1
            } else {
                break
            }
        }
        return location == line.range.location + end
    }
}
