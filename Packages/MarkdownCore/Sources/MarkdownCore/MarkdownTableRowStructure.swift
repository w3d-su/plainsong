import Foundation

/// One GFM pipe-table row: its unescaped pipes and its cells, in absolute UTF-16 offsets.
///
/// The table helper (`TableEditing`: Tab/Enter/Format Table) and Experimental WYSIWYG
/// table presentation both read cells through this type, so a cell selected by Tab is the
/// same range the editor presents as cell content (`docs/table-wysiwyg-gates.md` T1).
public struct MarkdownTableRowStructure: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable {
        case none
        case left
        case center
        case right
    }

    public struct Cell: Equatable, Sendable {
        /// Everything between the cell's boundaries (pipes or line edges).
        public let rawRange: NSRange
        /// The cell's content without surrounding spaces and tabs. A cell of only spaces keeps
        /// its first space as content, so the caret has a place to rest in an empty cell.
        public let contentRange: NSRange
        /// The raw cell text with surrounding whitespace trimmed.
        public let trimmedText: String

        public init(rawRange: NSRange, contentRange: NSRange, trimmedText: String) {
            self.rawRange = rawRange
            self.contentRange = contentRange
            self.trimmedText = trimmedText
        }

        /// Whether this cell is a delimiter-row cell such as `---`, `:--`, `:-:` or `--:`.
        public var isDelimiter: Bool {
            MarkdownTableRowStructure.isDelimiterCell(trimmedText)
        }

        public var alignment: Alignment {
            MarkdownTableRowStructure.alignment(ofDelimiterCell: trimmedText)
        }
    }

    /// The row's line, without its line terminator.
    public let lineRange: NSRange
    /// Offsets of the row's unescaped `|` characters, in ascending order.
    public let pipeOffsets: [Int]
    public let hasLeadingPipe: Bool
    public let hasTrailingPipe: Bool
    public let cells: [Cell]

    /// Parses `line` (without its terminator), which starts at `lineStart` in the document.
    /// Returns nil when the line has no unescaped pipe.
    public init?(line: String, lineStart: Int) {
        guard lineStart >= 0, let layout = Layout(line), layout.storage.length <= Int.max - lineStart else {
            return nil
        }
        lineRange = NSRange(location: lineStart, length: layout.storage.length)
        pipeOffsets = layout.pipes.map { $0 + lineStart }
        hasLeadingPipe = layout.leading
        hasTrailingPipe = layout.trailing
        cells = layout.cells(at: lineStart)
    }

    /// Whether every cell is a delimiter cell, as in the row under a table's header.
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
        switch (trimmed.hasPrefix(":"), trimmed.hasSuffix(":")) {
        case (true, true):
            return .center
        case (true, false):
            return .left
        case (false, true):
            return .right
        case (false, false):
            return .none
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
            (0 ..< count).allSatisfy { column in
                MarkdownTableRowStructure.isDelimiterCell(storage.substring(with: rawRange(of: column)))
            }
        }

        func cells(at lineStart: Int) -> [Cell] {
            (0 ..< count).map { column in
                let raw = rawRange(of: column)
                return Cell(rawRange: NSRange(location: lineStart + raw.location, length: raw.length),
                            contentRange: contentRange(of: column, at: lineStart),
                            trimmedText: MarkdownTextEditingSupport.trimSpaces(storage.substring(with: raw)))
            }
        }

        func contentRange(of column: Int, at lineStart: Int) -> NSRange {
            let content = trimmedContentRange(rawRange(of: column), in: storage)
            return NSRange(location: lineStart + content.location, length: content.length)
        }

        private func rawRange(of column: Int) -> NSRange {
            let boundary = column + (leading ? 1 : 0)
            let start = boundary == 0 ? 0 : pipes[boundary - 1] + 1
            let end = boundary == pipes.count ? storage.length : pipes[boundary]
            return NSRange(location: start, length: end - start)
        }
    }

    private static func trimmedContentRange(_ range: NSRange, in storage: NSString) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        while start < end, isSpace(storage.character(at: start)) {
            start += 1
        }
        while end > start, isSpace(storage.character(at: end - 1)) {
            end -= 1
        }
        if start == end, range.length > 0 {
            start = range.location
            end = range.location + 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func isSpace(_ unit: unichar) -> Bool {
        unit == 32 || unit == 9
    }
}
