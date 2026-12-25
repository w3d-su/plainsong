import Foundation

enum MarkdownBlockContainer: Equatable {
    case blockQuote
    case listItem(contentIndent: Int)

    var continuationPrefix: String {
        switch self {
        case .blockQuote: "> "
        case let .listItem(indent): String(repeating: " ", count: indent)
        }
    }
}

struct MarkdownParagraphLine: Equatable {
    let start: Int
    let contentStart: Int
    let end: Int
    let terminatorEnd: Int
    let isLazy: Bool
    let keepsPrefix: Bool
}

struct MarkdownParagraph: Equatable {
    let lines: [MarkdownParagraphLine]
    let containers: [MarkdownBlockContainer]

    var continuationPrefix: String {
        containers.map(\.continuationPrefix).joined()
    }

    var blankLinePrefix: String {
        var prefix = continuationPrefix
        while prefix.last == " " {
            prefix.removeLast()
        }
        return prefix
    }
}

/// Finds multi-line Markdown/MDX paragraphs matching micromark/remark block rules.
struct MarkdownParagraphScanner {
    enum OpenLeaf: Equatable {
        case none, paragraph
        case fence(marker: UInt16, length: Int)
        case indentedCode
        case html(MarkdownHTMLBlockEnd)
        case mdx(MarkdownMDXBalance)
        case table
    }

    struct SourceLine { let start: Int; let end: Int; let terminatorEnd: Int }
    private struct OpenContainer { let container: MarkdownBlockContainer; var hasContent: Bool }
    private struct ParagraphDraft {
        var lines: [MarkdownParagraphLine] = []
        var containers: [MarkdownBlockContainer] = []
        var isExcluded = false
    }

    let units: [UInt16]
    let fileKind: FileKind
    let followsMDXAcrossLines: Bool
    var mdxLookaheadEnd = 0
    private var stack: [OpenContainer] = []
    private var leaf = OpenLeaf.none
    private var draft = ParagraphDraft()
    private var paragraphs: [MarkdownParagraph] = []
    private var isTrusted = true
    private var staysUntrusted = false
    private var previousLineWasBlank = true

    init(units: [UInt16], fileKind: FileKind, followsMDXAcrossLines: Bool = true) {
        self.units = units
        self.fileKind = fileKind
        self.followsMDXAcrossLines = followsMDXAcrossLines
    }

    var isInContainer: Bool {
        !stack.isEmpty
    }

    func makeCursor(from start: Int, to end: Int) -> MarkdownLineCursor {
        MarkdownLineCursor(units: units, start: start, end: end, allowsIndentedCode: fileKind != .mdx)
    }

    static func paragraphs(
        in units: [UInt16], from start: Int, fileKind: FileKind, stopAfterUTF16: Int? = nil
    ) -> [MarkdownParagraph] {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind)
        var lineStart = start
        while lineStart < units.count {
            if let limit = stopAfterUTF16, lineStart > limit, scanner.leaf != .paragraph { break }
            var end = lineStart
            while end < units.count, units[end] != MarkdownUnit.lineFeed, units[end] != MarkdownUnit.carriageReturn {
                end += 1
            }
            var terminatorEnd = end
            if end < units.count {
                let isCRLF = units[end] == MarkdownUnit.carriageReturn && end + 1 < units.count
                    && units[end + 1] == MarkdownUnit.lineFeed
                terminatorEnd += isCRLF ? 2 : 1
            }
            scanner.process(SourceLine(start: lineStart, end: end, terminatorEnd: terminatorEnd))
            lineStart = terminatorEnd
        }
        scanner.closeLeaf()
        return scanner.paragraphs
    }

    private mutating func process(_ line: SourceLine) {
        var cursor = makeCursor(from: line.start, to: line.end)
        let isBlank = cursor.isBlank
        if !isTrusted, !staysUntrusted, previousLineWasBlank, !isBlank, cursor.indent == 0,
           cursor.current != MarkdownUnit.greaterThan
        { isTrusted = true }
        defer {
            previousLineWasBlank = isBlank
            if !isTrusted, !staysUntrusted, mayOpenBlockAcrossBlankLines(from: line.start, to: line.end) {
                staysUntrusted = true
            }
        }
        var depth = matchContainers(&cursor)
        let allMatched = depth == stack.count
        if allMatched, continueLeaf(&cursor) { return }
        if allMatched, endParagraphAsHeadingOrTable(at: cursor) { return }
        let paragraphIsOpen = leaf == .paragraph
        let opened = openContainers(&cursor, depth: &depth, paragraphIsOpen: paragraphIsOpen && allMatched)
        if !opened, paragraphIsOpen, continueParagraph(at: cursor, line: line, isLazy: !allMatched) { return }
        closeContainers(deeperThan: depth)
        closeLeaf()
        openLeaf(at: &cursor, line: line)
    }

    private mutating func matchContainers(_ cursor: inout MarkdownLineCursor) -> Int {
        var matched = 0
        while matched < stack.count {
            let continued = switch stack[matched].container {
            case .blockQuote: Self.continueBlockQuote(&cursor)
            case let .listItem(indent): Self.continueListItem(
                    &cursor,
                    contentIndent: indent,
                    hasContent: stack[matched].hasContent
                )
            }
            guard continued else { break }
            matched += 1
        }
        return matched
    }

    private static func continueBlockQuote(_ cursor: inout MarkdownLineCursor) -> Bool {
        guard !cursor.isIndented,
              cursor.unit(at: cursor.nextNonspace.offset) == MarkdownUnit.greaterThan else { return false }
        cursor.advanceToNextNonspace()
        cursor.advance(characters: 1)
        if MarkdownUnit.isSpaceOrTab(cursor.current) { cursor.advance(columns: 1) }
        return true
    }

    private static func continueListItem(_ cursor: inout MarkdownLineCursor, contentIndent: Int,
                                         hasContent: Bool) -> Bool
    {
        if cursor.isBlank {
            guard hasContent else { return false }
            cursor.advanceToNextNonspace()
            return true
        }
        guard cursor.indent >= contentIndent else { return false }
        cursor.advance(columns: contentIndent)
        return true
    }

    private mutating func continueLeaf(_ cursor: inout MarkdownLineCursor) -> Bool {
        switch leaf {
        case .none, .paragraph: return false
        case let .fence(marker, length):
            if isClosingFence(at: cursor, marker: marker, length: length) { leaf = .none }
            return true
        case .indentedCode:
            if cursor.isBlank || cursor.isIndented { return true }
            leaf = .none
            return false
        case let .html(end):
            if end.isEnded(byLineIn: units, from: cursor.offset, to: cursor.end, isBlank: cursor.isBlank) {
                leaf = .none
            }
            return true
        case let .mdx(balance):
            return continueMDXLeaf(balance, at: cursor)
        case .table:
            return continueTableLeaf(at: cursor)
        }
    }

    private mutating func continueMDXLeaf(_ existing: MarkdownMDXBalance, at cursor: MarkdownLineCursor) -> Bool {
        var balance = existing
        if balance.isBalanced, balance.mode == .markup {
            leaf = .none
            return false
        }
        if balance.isBalanced, cursor.isBlank {
            leaf = .none
        } else {
            balance.consumeLine(units, from: cursor.offset, to: cursor.end)
            leaf = .mdx(balance)
        }
        return true
    }

    private mutating func continueTableLeaf(at cursor: MarkdownLineCursor) -> Bool {
        if cursor.isBlank {
            leaf = .none
            return true
        }
        guard startsBlock(at: cursor) else { return true }
        isTrusted = false
        leaf = .none
        return false
    }

    private mutating func startsBlock(at cursor: MarkdownLineCursor) -> Bool {
        guard !cursor.isIndented else { return false }
        if cursor.unit(at: cursor.nextNonspace.offset) == MarkdownUnit.greaterThan { return true }
        var listCursor = cursor
        return listItemStart(&listCursor, interruptsParagraph: false) != nil
            || leafStart(at: cursor, interruptsParagraph: false) != nil
    }

    private mutating func endParagraphAsHeadingOrTable(at cursor: MarkdownLineCursor) -> Bool {
        guard leaf == .paragraph, !cursor.isIndented else { return false }
        if isSetextUnderline(at: cursor) { draft = ParagraphDraft(); leaf = .none; return true }
        guard let header = draft.lines.last, let isSure = tableStart(at: cursor, header: header) else { return false }
        if !isSure || header.isLazy { isTrusted = false }
        draft.lines.removeLast()
        closeLeaf()
        leaf = .table
        return true
    }

    private func tableStart(at cursor: MarkdownLineCursor, header: MarkdownParagraphLine) -> Bool? {
        let start = cursor.nextNonspace.offset
        guard let cells = delimiterRowCellCount(from: start, to: cursor.end) else {
            return looksLikeDelimiterRow(from: start, to: cursor.end) ? false : nil
        }
        var listCursor = cursor
        guard listItemStart(&listCursor, interruptsParagraph: true) == nil else { return nil }
        guard let headerCells = tableRowCellCount(from: header.contentStart, to: header.end) else { return false }
        return headerCells == cells ? true : nil
    }

    private mutating func openContainers(_ cursor: inout MarkdownLineCursor, depth: inout Int,
                                         paragraphIsOpen: Bool) -> Bool
    {
        var opened = false
        while !cursor.isIndented, let unit = cursor.unit(at: cursor.nextNonspace.offset) {
            if unit == MarkdownUnit.greaterThan {
                enter(.blockQuote, depth: &depth)
                _ = Self.continueBlockQuote(&cursor)
            } else if !isThematicBreak(from: cursor.nextNonspace.offset, to: cursor.end),
                      let contentIndent = listItemStart(&cursor, interruptsParagraph: paragraphIsOpen)
            {
                enter(.listItem(contentIndent: contentIndent), depth: &depth)
            } else { break }
            opened = true
        }
        return opened
    }

    private mutating func enter(_ container: MarkdownBlockContainer, depth: inout Int) {
        closeContainers(deeperThan: depth)
        closeLeaf()
        markContainersHaveContent()
        stack.append(OpenContainer(container: container, hasContent: false))
        depth = stack.count
    }
}

private extension MarkdownParagraphScanner {
    mutating func continueParagraph(at cursor: MarkdownLineCursor, line: SourceLine, isLazy: Bool) -> Bool {
        guard !cursor.isBlank else { return false }
        if !cursor.isIndented {
            if leafStart(at: cursor, interruptsParagraph: true) != nil { return false }
            if isLazy, fileKind == .markdown,
               leafStart(at: cursor, interruptsParagraph: false) == .leaf(.html(.blankLine))
            {
                isTrusted = false
                return false
            }
        }
        draft.lines.append(paragraphLine(line, at: cursor, isLazy: isLazy))
        return true
    }

    mutating func openLeaf(at cursor: inout MarkdownLineCursor, line: SourceLine) {
        guard !cursor.isBlank else { return }
        markContainersHaveContent()
        if cursor.isIndented {
            leaf = .indentedCode
            return
        }
        switch leafStart(at: cursor, interruptsParagraph: false) {
        case .singleLine: return
        case let .leaf(opened): leaf = opened
        case let .unsureLeaf(opened):
            isTrusted = false
            leaf = opened
        case .excludedParagraph: startParagraph(line, at: cursor, isExcluded: true)
        case .footnoteDefinition:
            isTrusted = false
            startParagraph(line, at: cursor, isExcluded: true)
        case nil: startParagraph(line, at: cursor, isExcluded: false)
        }
    }

    mutating func startParagraph(_ line: SourceLine, at cursor: MarkdownLineCursor, isExcluded: Bool) {
        draft = ParagraphDraft(
            lines: [paragraphLine(line, at: cursor, isLazy: false)],
            containers: stack.map(\.container),
            isExcluded: isExcluded || !isTrusted
        )
        leaf = .paragraph
    }

    func paragraphLine(_ line: SourceLine, at cursor: MarkdownLineCursor, isLazy: Bool) -> MarkdownParagraphLine {
        let next = cursor.nextNonspace
        let prefixHasTab = units[line.start ..< next.offset].contains(MarkdownUnit.tab)
        return MarkdownParagraphLine(
            start: line.start, contentStart: next.offset, end: line.end, terminatorEnd: line.terminatorEnd,
            isLazy: isLazy,
            keepsPrefix: !isLazy && !prefixHasTab && (!cursor.allowsIndentedCode || next.column - cursor.column < 4)
        )
    }

    mutating func closeContainers(deeperThan depth: Int) {
        guard stack.count > depth else { return }
        closeLeaf()
        stack.removeLast(stack.count - depth)
    }

    mutating func closeLeaf() {
        if leaf == .paragraph, !draft.isExcluded, draft.lines.count > 1 {
            paragraphs.append(MarkdownParagraph(lines: draft.lines, containers: draft.containers))
        }
        draft = ParagraphDraft()
        leaf = .none
    }

    mutating func markContainersHaveContent() {
        for idx in stack.indices {
            stack[idx].hasContent = true
        }
    }
}
