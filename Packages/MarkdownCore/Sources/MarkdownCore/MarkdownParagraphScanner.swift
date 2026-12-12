import Foundation

/// Finds the paragraphs of a Markdown or MDX source, line by line, for the line-break
/// conversions (`docs/decisions/2026-12-06-line-break-conversion-engine.md`).
///
/// It follows the CommonMark 0.31 block algorithm as commonmark.js implements it —
/// block quotes, list items, lazy continuation lines, setext headings — where micromark,
/// the preview's parser, agrees, and micromark where it does not; with the constructs
/// the preview's remark pipeline adds: GFM tables and footnote definitions, `$$` math
/// blocks and, in MDX, ESM, JSX and expression blocks and no indented code. Where it
/// cannot tell what the preview parses, it stops trusting its own reading and reports
/// no paragraph until both readings must agree again, so a paragraph it reports is one
/// the preview parses, in the same containers; it may miss a paragraph, never invent one.
/// `LineBreakConversionDifferentialTests` holds it to the preview's parser.
struct MarkdownParagraphScanner {
    private struct OpenContainer {
        let container: MarkdownBlockContainer
        var hasContent: Bool
    }

    private struct ParagraphDraft {
        var lines: [MarkdownParagraphLine] = []
        var containers: [MarkdownBlockContainer] = []
        /// A link reference or footnote definition: the scanner follows its extent but
        /// reports no paragraph.
        var isExcluded = false
    }

    let units: [UInt16]
    let fileKind: FileKind
    /// Whether an MDX tag or expression still open at the end of a line outside any
    /// container is followed to the line where it closes.
    let followsMDXAcrossLines: Bool
    /// End of the last multiline MDX probe rejected because prose followed it.
    var mdxLookaheadEnd = 0
    private var stack: [OpenContainer] = []
    private var leaf = OpenLeaf.none
    private var draft = ParagraphDraft()
    private var paragraphs: [MarkdownParagraph] = []
    /// Whether the scanner still reads the source as the preview does. Past a construct
    /// it cannot read for sure it reports no paragraph, until a line both readings must
    /// start at the top level: an unindented one after a blank line, outside block quotes.
    private var isTrusted = true
    /// An untrusted line may have opened a block that runs across blank lines (a fence,
    /// raw HTML, an MDX tag or expression, ESM), so no later line is trusted.
    private var staysUntrusted = false
    private var previousLineWasBlank = true

    init(units: [UInt16], fileKind: FileKind, followsMDXAcrossLines: Bool = true) {
        self.units = units
        self.fileKind = fileKind
        self.followsMDXAcrossLines = followsMDXAcrossLines
    }

    /// Whether any block quote or list item is open.
    var isInContainer: Bool {
        !stack.isEmpty
    }

    func makeCursor(from start: Int, to end: Int) -> MarkdownLineCursor {
        MarkdownLineCursor(units: units, start: start, end: end, allowsIndentedCode: fileKind != .mdx)
    }

    /// The paragraphs of more than one line in `units`, scanning from UTF-16 offset
    /// `start` (past frontmatter or a byte order mark) to the end, in source order.
    static func paragraphs(in units: [UInt16], from start: Int, fileKind: FileKind) -> [MarkdownParagraph] {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind)
        var lineStart = start
        while lineStart < units.count {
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

    // MARK: - Lines

    private mutating func process(_ line: SourceLine) {
        var cursor = makeCursor(from: line.start, to: line.end)
        let isBlank = cursor.isBlank
        if !isTrusted, !staysUntrusted, previousLineWasBlank, !isBlank, cursor.indent == 0,
           cursor.current != MarkdownUnit.greaterThan
        {
            isTrusted = true
        }
        defer {
            previousLineWasBlank = isBlank
            if !isTrusted, !staysUntrusted, mayOpenBlockAcrossBlankLines(from: line.start, to: line.end) {
                staysUntrusted = true
            }
        }
        var depth = matchContainers(&cursor)
        let allMatched = depth == stack.count
        if allMatched, continueLeaf(&cursor) {
            return
        }
        if allMatched, endParagraphAsHeadingOrTable(at: cursor) {
            return
        }
        let paragraphIsOpen = leaf == .paragraph
        // micromark applies a list item's paragraph-interruption rules only when the line
        // continued every container; otherwise `2.` starts a list (or a sibling item).
        let opened = openContainers(&cursor, depth: &depth, paragraphIsOpen: paragraphIsOpen && allMatched)
        if !opened, paragraphIsOpen, continueParagraph(at: cursor, line: line, isLazy: !allMatched) {
            return
        }
        closeContainers(deeperThan: depth)
        closeLeaf()
        openLeaf(at: &cursor, line: line)
    }

    /// The number of open containers, outermost first, that the line continues.
    private mutating func matchContainers(_ cursor: inout MarkdownLineCursor) -> Int {
        var matched = 0
        while matched < stack.count {
            let continued = switch stack[matched].container {
            case .blockQuote:
                Self.continueBlockQuote(&cursor)
            case let .listItem(contentIndent):
                Self.continueListItem(&cursor, contentIndent: contentIndent, hasContent: stack[matched].hasContent)
            }
            guard continued else { break }
            matched += 1
        }
        return matched
    }

    private static func continueBlockQuote(_ cursor: inout MarkdownLineCursor) -> Bool {
        guard !cursor.isIndented, cursor.unit(at: cursor.nextNonspace.offset) == MarkdownUnit.greaterThan else {
            return false
        }
        cursor.advanceToNextNonspace()
        cursor.advance(characters: 1)
        if MarkdownUnit.isSpaceOrTab(cursor.current) {
            cursor.advance(columns: 1)
        }
        return true
    }

    private static func continueListItem(
        _ cursor: inout MarkdownLineCursor,
        contentIndent: Int,
        hasContent: Bool
    ) -> Bool {
        if cursor.isBlank {
            // A list item that began with a blank line ends at a second one.
            guard hasContent else { return false }
            cursor.advanceToNextNonspace()
            return true
        }
        guard cursor.indent >= contentIndent else { return false }
        cursor.advance(columns: contentIndent)
        return true
    }

    /// Continues a leaf that is not a paragraph; `true` when the leaf took the line.
    private mutating func continueLeaf(_ cursor: inout MarkdownLineCursor) -> Bool {
        switch leaf {
        case .none, .paragraph:
            return false
        case let .fence(marker, length):
            if isClosingFence(at: cursor, marker: marker, length: length) {
                leaf = .none
            }
            return true
        case .indentedCode:
            if cursor.isBlank || cursor.isIndented {
                return true
            }
            leaf = .none
            return false
        case let .html(end):
            if end.isEnded(byLineIn: units, from: cursor.offset, to: cursor.end, isBlank: cursor.isBlank) {
                leaf = .none
            }
            return true
        case var .mdx(balance):
            if balance.isBalanced, balance.mode == .markup {
                // JSX and expression flow ends with the line that closes it.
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
        case .table:
            if cursor.isBlank {
                leaf = .none
                return true
            }
            // The preview ends a table where another block starts, by rules the scanner
            // does not follow exactly.
            guard startsBlock(at: cursor) else { return true }
            distrust()
            leaf = .none
            return false
        }
    }

    private mutating func startsBlock(at cursor: MarkdownLineCursor) -> Bool {
        guard !cursor.isIndented else { return false }
        if cursor.unit(at: cursor.nextNonspace.offset) == MarkdownUnit.greaterThan {
            return true
        }
        var listCursor = cursor
        return listItemStart(&listCursor, interruptsParagraph: false) != nil
            || leafStart(at: cursor, interruptsParagraph: false) != nil
    }

    /// A setext underline turns the open paragraph into a heading; a GFM delimiter row
    /// turns its last line into a table header. A row the scanner is unsure of is read
    /// as a delimiter row, untrusted: the paragraph's other lines are its own either way.
    private mutating func endParagraphAsHeadingOrTable(at cursor: MarkdownLineCursor) -> Bool {
        guard leaf == .paragraph, !cursor.isIndented else { return false }
        if isSetextUnderline(at: cursor) {
            draft = ParagraphDraft()
            leaf = .none
            return true
        }
        guard let header = draft.lines.last, let isSure = tableStart(at: cursor, header: header) else { return false }
        if !isSure || header.isLazy {
            distrust()
        }
        draft.lines.removeLast()
        closeLeaf()
        leaf = .table
        return true
    }

    /// Whether the line under `header` makes it a table header: `true` when the preview
    /// reads a table, `false` when it may, `nil` when it does not. A delimiter row needs
    /// as many cells as the header, and a list item that starts on it (`- | -`) wins.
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

    /// Opens the block quotes and list items that start on the line; `true` when any did.
    /// On a line that interrupts a paragraph, micromark holds every list item opened on
    /// it to the interruption rules, nested ones too: under a paragraph, `> *` is a
    /// block quote with the text `*`.
    private mutating func openContainers(
        _ cursor: inout MarkdownLineCursor,
        depth: inout Int,
        paragraphIsOpen: Bool
    ) -> Bool {
        var opened = false
        while !cursor.isIndented, let unit = cursor.unit(at: cursor.nextNonspace.offset) {
            if unit == MarkdownUnit.greaterThan {
                enter(.blockQuote, depth: &depth)
                _ = Self.continueBlockQuote(&cursor)
            } else if !isThematicBreak(from: cursor.nextNonspace.offset, to: cursor.end),
                      let contentIndent = listItemStart(&cursor, interruptsParagraph: paragraphIsOpen)
            {
                enter(.listItem(contentIndent: contentIndent), depth: &depth)
            } else {
                break
            }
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

    /// Adds the line to the open paragraph unless it is blank or starts a block that
    /// interrupts a paragraph.
    private mutating func continueParagraph(at cursor: MarkdownLineCursor, line: SourceLine, isLazy: Bool) -> Bool {
        guard !cursor.isBlank else { return false }
        if !cursor.isIndented {
            if leafStart(at: cursor, interruptsParagraph: true) != nil {
                return false
            }
            // micromark lets a lone HTML tag interrupt a paragraph on a lazy line and puts
            // it in the containers the line did not continue.
            if isLazy, fileKind == .markdown,
               leafStart(at: cursor, interruptsParagraph: false) == .leaf(.html(.blankLine))
            {
                distrust()
                return false
            }
        }
        draft.lines.append(paragraphLine(line, at: cursor, isLazy: isLazy))
        return true
    }

    private mutating func openLeaf(at cursor: inout MarkdownLineCursor, line: SourceLine) {
        guard !cursor.isBlank else { return }
        markContainersHaveContent()
        if cursor.isIndented {
            leaf = .indentedCode
            return
        }
        switch leafStart(at: cursor, interruptsParagraph: false) {
        case .singleLine:
            return
        case let .leaf(opened):
            leaf = opened
        case let .unsureLeaf(opened):
            distrust()
            leaf = opened
        case .excludedParagraph:
            startParagraph(line, at: cursor, isExcluded: true)
        case .footnoteDefinition:
            // A footnote definition is a container the scanner does not follow.
            distrust()
            startParagraph(line, at: cursor, isExcluded: true)
        case nil:
            startParagraph(line, at: cursor, isExcluded: false)
        }
    }

    private mutating func startParagraph(_ line: SourceLine, at cursor: MarkdownLineCursor, isExcluded: Bool) {
        draft = ParagraphDraft(
            lines: [paragraphLine(line, at: cursor, isLazy: false)],
            containers: stack.map(\.container),
            isExcluded: isExcluded || !isTrusted
        )
        leaf = .paragraph
    }

    private func paragraphLine(
        _ line: SourceLine,
        at cursor: MarkdownLineCursor,
        isLazy: Bool
    ) -> MarkdownParagraphLine {
        let next = cursor.nextNonspace
        let prefixHasTab = units[line.start ..< next.offset].contains(MarkdownUnit.tab)
        return MarkdownParagraphLine(
            start: line.start,
            contentStart: next.offset,
            end: line.end,
            terminatorEnd: line.terminatorEnd,
            isLazy: isLazy,
            keepsPrefix: !isLazy && !prefixHasTab && (!cursor.allowsIndentedCode || next.column - cursor.column < 4)
        )
    }

    // MARK: - Closing

    private mutating func closeContainers(deeperThan depth: Int) {
        guard stack.count > depth else { return }
        closeLeaf()
        stack.removeLast(stack.count - depth)
    }

    private mutating func closeLeaf() {
        if leaf == .paragraph, !draft.isExcluded, draft.lines.count > 1 {
            paragraphs.append(MarkdownParagraph(lines: draft.lines, containers: draft.containers))
        }
        draft = ParagraphDraft()
        leaf = .none
    }

    private mutating func distrust() {
        isTrusted = false
    }

    private mutating func markContainersHaveContent() {
        for index in stack.indices {
            stack[index].hasContent = true
        }
    }
}
