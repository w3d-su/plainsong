import Foundation

/// A block container a paragraph sits in.
enum MarkdownBlockContainer: Equatable {
    case blockQuote, listItem(contentIndent: Int)

    /// What a continuation line writes for this container: `> ` for a block quote and
    /// the content indentation for a list item.
    var continuationPrefix: String {
        switch self {
        case .blockQuote: "> "
        case let .listItem(indent): String(repeating: " ", count: indent)
        }
    }
}

/// One source line of a paragraph, in UTF-16 offsets of the source.
struct MarkdownParagraphLine: Equatable {
    let start: Int, contentStart: Int, end: Int, terminatorEnd: Int, isLazy: Bool, keepsPrefix: Bool
}

/// A paragraph the scanner found, with the containers it sits in, outermost first.
struct MarkdownParagraph: Equatable {
    let lines: [MarkdownParagraphLine], containers: [MarkdownBlockContainer]
    /// What a line of this paragraph writes before its text when it must state every
    /// container, as a lazy line moved below a new blank line does.
    var continuationPrefix: String {
        containers.map(\.continuationPrefix).joined()
    }

    /// A blank line inside this paragraph's containers: the continuation prefix without
    /// its trailing spaces (`>` in a block quote, nothing in a list item).
    var blankLinePrefix: String {
        String(continuationPrefix.reversed().drop { $0 == " " }.reversed())
    }
}

/// Finds multi-line Markdown/MDX paragraphs matching micromark/remark block rules.
struct MarkdownParagraphScanner {
    /// The leaf block a line continues, if any.
    enum OpenLeaf: Equatable {
        case none, paragraph, indentedCode, table
        case fence(marker: UInt16, length: Int), html(MarkdownHTMLBlockEnd), mdx(MarkdownMDXBalance)

        /// Fenced and indented code, and `$$` math, which opens and closes like a fence.
        var isCode: Bool {
            if case .fence = self { return true }
            return self == .indentedCode
        }
    }

    private struct OpenContainer {
        let container: MarkdownBlockContainer
        var hasContent: Bool, isFootnote = false
    }

    private struct ParagraphDraft {
        var lines: [MarkdownParagraphLine] = [], containers: [MarkdownBlockContainer] = [], isExcluded = false
    }

    let units: [UInt16], fileKind: FileKind, followsMDXAcrossLines: Bool
    /// Whether to read `[^1]:` as a container. The line break conversion leaves a definition alone.
    private var opensFootnotes = false
    /// End of the last multiline MDX probe rejected because prose followed it.
    var mdxLookaheadEnd = 0
    private var stack: [OpenContainer] = [], leaf = OpenLeaf.none, draft = ParagraphDraft()
    private var paragraphs: [MarkdownParagraph] = [], codeLineEnds: Set<Int> = []
    private var isTrusted = true, staysUntrusted = false, previousLineWasBlank = true

    init(units: [UInt16], fileKind: FileKind, followsMDXAcrossLines: Bool = true) {
        self.units = units
        self.fileKind = fileKind
        self.followsMDXAcrossLines = followsMDXAcrossLines
    }

    /// Whether any block quote or list item is open.
    var isInContainer: Bool {
        !stack.isEmpty
    }

    func cursor(from start: Int, to end: Int) -> MarkdownLineCursor {
        MarkdownLineCursor(units: units, end: end, allowsIndentedCode: fileKind != .mdx, offset: start)
    }

    static func paragraphs(
        in units: [UInt16], from start: Int, fileKind: FileKind, stopAfterUTF16: Int? = nil
    ) -> [MarkdownParagraph] {
        scanned(units, from: start, fileKind: fileKind, stopAfterUTF16: stopAfterUTF16).paragraphs
    }

    /// The ends, before the terminator, of the lines up to `limit` that code and math blocks take,
    /// fence lines included. All lines of a footnote definition below its first count too: they are
    /// indented by four columns, where the heading commands do not see a `#`.
    static func codeLineEnds(
        in units: [UInt16], from start: Int, fileKind: FileKind, stopAfterUTF16 limit: Int
    ) -> Set<Int> {
        scanned(units, from: start, fileKind: fileKind, stopAfterUTF16: limit, opensFootnotes: true).codeLineEnds
    }

    private static func scanned(
        _ units: [UInt16], from start: Int, fileKind: FileKind, stopAfterUTF16: Int?, opensFootnotes: Bool = false
    ) -> MarkdownParagraphScanner {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind)
        scanner.opensFootnotes = opensFootnotes
        var lineStart = start
        while lineStart < units.count {
            if let limit = stopAfterUTF16, lineStart > limit, scanner.leaf != .paragraph { break }
            let end: Int = units[lineStart...].firstIndex { $0 == 0x0A || $0 == 0x0D } ?? units.count
            let isCRLF = end + 1 < units.count && units[end] == 0x0D && units[end + 1] == 0x0A
            let termEnd = end < units.count ? end + (isCRLF ? 2 : 1) : end
            scanner.process(start: lineStart, end: end, termEnd: termEnd)
            lineStart = termEnd
        }
        scanner.closeLeaf()
        return scanner
    }

    private mutating func process(start: Int, end: Int, termEnd: Int) {
        var cur = cursor(from: start, to: end)
        let isBlank = cur.isBlank
        if !isTrusted, !staysUntrusted, previousLineWasBlank, !isBlank, cur.nextNonspace.column == 0,
           cur.current != 0x3E
        {
            isTrusted = true
        }
        defer {
            previousLineWasBlank = isBlank
            if !isTrusted, !staysUntrusted, mayOpenBlockAcrossBlankLines(from: start, to: end) { staysUntrusted = true }
        }
        var depth = matchContainers(&cur)
        if stack.prefix(depth).contains(where: \.isFootnote) { codeLineEnds.insert(end) }
        let allMatched = depth == stack.count, wasCode = leaf.isCode
        if allMatched, continueLeaf(&cur) || endParagraphAsHeadingOrTable(at: cur) {
            if wasCode { codeLineEnds.insert(end) }
            return
        }
        let paragraphIsOpen = leaf == .paragraph
        let opened = openContainers(&cur, depth: &depth, paragraphIsOpen: paragraphIsOpen && allMatched)
        if !opened, paragraphIsOpen, continueParagraph(
            at: cur,
            start: start,
            end: end,
            termEnd: termEnd,
            isLazy: !allMatched
        ) {
            return
        }
        if stack.count > depth {
            closeLeaf()
            stack.removeLast(stack.count - depth)
        }
        closeLeaf()
        openLeaf(at: cur, start: start, end: end, termEnd: termEnd)
        if leaf.isCode { codeLineEnds.insert(end) }
    }

    /// The number of open containers, outermost first, that the line continues.
    private mutating func matchContainers(_ cur: inout MarkdownLineCursor) -> Int {
        var matched = 0
        while matched < stack.count {
            switch stack[matched].container {
            case .blockQuote:
                guard Self.continueBlockQuote(&cur) else { return matched }
            case let .listItem(indent):
                if cur.isBlank {
                    guard stack[matched].hasContent else { return matched }
                    (cur.offset, cur.column) = cur.nextNonspace
                } else if cur.nextNonspace.column - cur.column >= indent {
                    cur.advance(columns: indent)
                } else { return matched }
            }
            matched += 1
        }
        return matched
    }

    private static func continueBlockQuote(_ cur: inout MarkdownLineCursor) -> Bool {
        let next = cur.nextNonspace
        guard !cur.isIndented, next.offset < cur.end, cur.units[next.offset] == 0x3E else { return false }
        cur.offset = next.offset + 1
        cur.column = next.column + 1
        if cur.current?.isSpaceOrTab == true { cur.advance(columns: 1) }
        return true
    }

    /// Continues a leaf that is not a paragraph; `true` when the leaf took the line.
    private mutating func continueLeaf(_ cur: inout MarkdownLineCursor) -> Bool {
        switch leaf {
        case .none, .paragraph: return false
        case let .fence(marker, length):
            if isClosingFence(at: cur, marker: marker, length: length) { leaf = .none }
            return true
        case .indentedCode:
            if cur.isBlank || cur.isIndented { return true }
            leaf = .none
            return false
        case let .html(end):
            if end.isEnded(byLineIn: units, from: cur.offset, to: cur.end, isBlank: cur.isBlank) { leaf = .none }
            return true
        case let .mdx(balance): return continueMDX(balance, at: cur)
        case .table: return continueTable(at: cur)
        }
    }

    private mutating func continueMDX(_ existing: MarkdownMDXBalance, at cur: MarkdownLineCursor) -> Bool {
        if existing.isBalanced, existing.mode == .markup {
            leaf = .none
            return false
        }
        if existing.isBalanced, cur.isBlank {
            leaf = .none
            return true
        }
        var balance = existing
        balance.consumeLine(units, from: cur.offset, to: cur.end)
        leaf = .mdx(balance)
        return true
    }

    private mutating func continueTable(at cur: MarkdownLineCursor) -> Bool {
        if cur.isBlank {
            leaf = .none
            return true
        }
        let next = cur.nextNonspace.offset
        var listCur = cur
        let interrupts = !cur.isIndented && ((next < cur.end && units[next] == 0x3E)
            || listItemStart(&listCur, interruptsParagraph: false) != nil
            || leafStart(at: cur, interruptsParagraph: false) != nil)
        guard interrupts else { return true }
        isTrusted = false
        leaf = .none
        return false
    }

    /// A setext underline turns the open paragraph into a heading; a GFM delimiter row
    /// turns its last line into a table header. A row the scanner is unsure of is read
    /// as a delimiter row, untrusted: the paragraph's other lines are its own either way.
    private mutating func endParagraphAsHeadingOrTable(at cur: MarkdownLineCursor) -> Bool {
        guard leaf == .paragraph, !cur.isIndented else { return false }
        if isSetextUnderline(at: cur) {
            draft = ParagraphDraft()
            leaf = .none
            return true
        }
        guard let header = draft.lines.last, let isSure = tableStart(at: cur, header: header) else { return false }
        if !isSure || header.isLazy { isTrusted = false }
        draft.lines.removeLast()
        closeLeaf()
        leaf = .table
        return true
    }

    /// Whether the line under `header` makes it a table header: `true` when the preview
    /// reads a table, `false` when it may, `nil` when it does not. A delimiter row needs
    /// as many cells as the header, and a list item that starts on it (`- | -`) wins.
    private func tableStart(at cur: MarkdownLineCursor, header: MarkdownParagraphLine) -> Bool? {
        let start = cur.nextNonspace.offset
        guard let cells = delimiterRowCellCount(from: start, to: cur.end) else {
            return looksLikeDelimiterRow(from: start, to: cur.end) ? false : nil
        }
        var listCur = cur
        guard listItemStart(&listCur, interruptsParagraph: true) == nil else { return nil }
        guard let headerCells = tableRowCellCount(from: header.contentStart, to: header.end) else { return false }
        return headerCells == cells ? true : nil
    }

    /// Opens the block quotes and list items that start on the line; `true` when any did.
    /// On a line that interrupts a paragraph, micromark holds every list item opened on
    /// it to the interruption rules, nested ones too: under a paragraph, `> *` is a
    /// block quote with the text `*`.
    private mutating func openContainers(_ cur: inout MarkdownLineCursor, depth: inout Int,
                                         paragraphIsOpen: Bool) -> Bool
    {
        var opened = false
        while !cur.isIndented {
            let next = cur.nextNonspace.offset
            guard next < cur.end else { break }
            let container: MarkdownBlockContainer
            var isFootnote = false
            if units[next] == 0x3E {
                container = .blockQuote
                _ = Self.continueBlockQuote(&cur)
            } else if !isThematicBreak(from: next, to: cur.end),
                      let indent = listItemStart(&cur, interruptsParagraph: paragraphIsOpen)
            {
                container = .listItem(contentIndent: indent)
            } else if opensFootnotes, leafStart(at: cur, interruptsParagraph: true) == .footnoteDefinition,
                      let close = units[next ..< cur.end].firstIndex(of: 0x5D),
                      !units[next ..< close].contains(where: \.isSpaceOrTab)
            {
                container = .listItem(contentIndent: 4)
                isFootnote = true
                cur.column = cur.nextNonspace.column + close + 2 - next
                cur.offset = close + 2
                (cur.offset, cur.column) = cur.nextNonspace
            } else { break }
            if stack.count > depth {
                closeLeaf()
                stack.removeLast(stack.count - depth)
            }
            closeLeaf()
            for idx in stack.indices {
                stack[idx].hasContent = true
            }
            stack.append(OpenContainer(container: container, hasContent: isFootnote, isFootnote: isFootnote))
            depth = stack.count
            opened = true
        }
        return opened
    }

    /// Adds the line to the open paragraph unless it is blank or starts a block that
    /// interrupts a paragraph.
    private mutating func continueParagraph(
        at cur: MarkdownLineCursor, start: Int, end: Int, termEnd: Int, isLazy: Bool
    ) -> Bool {
        guard !cur.isBlank else { return false }
        if !cur.isIndented {
            if leafStart(at: cur, interruptsParagraph: true) != nil { return false }
            // micromark lets a lone HTML tag interrupt a paragraph on a lazy line and puts
            // it in the containers the line did not continue.
            if isLazy, fileKind == .markdown,
               leafStart(at: cur, interruptsParagraph: false) == .leaf(.html(.blankLine))
            {
                isTrusted = false
                return false
            }
        }
        draft.lines.append(makeLine(start: start, end: end, termEnd: termEnd, at: cur, isLazy: isLazy))
        return true
    }

    private mutating func openLeaf(at cur: MarkdownLineCursor, start: Int, end: Int, termEnd: Int) {
        guard !cur.isBlank else { return }
        for idx in stack.indices {
            stack[idx].hasContent = true
        }
        if cur.isIndented {
            leaf = .indentedCode
            return
        }
        let excluded: Bool
        switch leafStart(at: cur, interruptsParagraph: false) {
        case .singleLine: return
        case let .leaf(opened):
            leaf = opened
            return
        case let .unsureLeaf(opened):
            isTrusted = false
            leaf = opened
            return
        case .excludedParagraph: excluded = true
        case .footnoteDefinition:
            isTrusted = false
            excluded = true
        case nil: excluded = false
        }
        draft = ParagraphDraft(
            lines: [makeLine(start: start, end: end, termEnd: termEnd, at: cur, isLazy: false)],
            containers: stack.map(\.container), isExcluded: excluded || !isTrusted
        )
        leaf = .paragraph
    }

    private func makeLine(start: Int, end: Int, termEnd: Int, at cur: MarkdownLineCursor,
                          isLazy: Bool) -> MarkdownParagraphLine
    {
        let next = cur.nextNonspace
        let keepsPrefix = !isLazy && !units[start ..< next.offset].contains(0x09)
            && (!cur.allowsIndentedCode || next.column - cur.column < 4)
        return MarkdownParagraphLine(
            start: start, contentStart: next.offset, end: end, terminatorEnd: termEnd,
            isLazy: isLazy, keepsPrefix: keepsPrefix
        )
    }

    private mutating func closeLeaf() {
        if leaf == .paragraph, !draft.isExcluded, draft.lines.count > 1 {
            paragraphs.append(MarkdownParagraph(lines: draft.lines, containers: draft.containers))
        }
        draft = ParagraphDraft()
        leaf = .none
    }
}
