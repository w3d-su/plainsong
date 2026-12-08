import Foundation

enum TableEditing {
    static func format(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .format) else { return nil }

        let formatted = block.formattedText()
        guard formatted != block.storage.substring(with: block.range) else { return nil }

        return MarkdownTextEditingSupport.replacement(
            range: block.range,
            string: formatted,
            selection: NSRange(
                location: min(selection.location,
                              block.range.location + MarkdownTextEditingSupport.utf16Length(formatted)),
                length: 0
            )
        )
    }

    static func handleTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        guard let block = TableBlock(containing: selection.location, in: text, for: .navigation) else { return nil }
        let ranges = block.rows.filter { $0.line.range != block.delimiter.range }.flatMap { row in
            (0 ..< row.layout.count).map { row.layout.contentRange(of: $0, at: row.line.range.location) }
        }
        guard let currentIndex = ranges.lastIndex(where: { $0.location <= selection.location }) else { return nil }

        let targetIndex = backwards ? currentIndex - 1 : currentIndex + 1
        guard ranges.indices.contains(targetIndex) else { return nil }

        return MarkdownTextEditingSupport.replacement(
            range: NSRange(location: selection.location, length: 0),
            string: "",
            selection: ranges[targetIndex]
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
        var cursor = line
        while let previous = MarkdownTextEditingSupport.line(before: cursor, in: storage),
              let row = TableRow(line: previous)
        {
            collected.append(row)
            cursor = previous
        }
        collected.reverse()
        let currentIndex = collected.count - 1
        cursor = line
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
        string.unicodeScalars.reduce(0) { width, scalar in
            if scalar.properties.isEmojiPresentation || scalar.value >= 0x1100 {
                width + 2
            } else {
                width + 1
            }
        }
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
    let line: MarkdownLine
    let layout: MarkdownTableRowStructure.Layout

    var cells: [MarkdownTableRowStructure.Cell] {
        layout.cells(at: line.range.location)
    }

    var isDelimiter: Bool {
        line.text.utf8.contains(45) && cells.allSatisfy(\.isDelimiter)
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
