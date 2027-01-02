import Foundation

/// What starts at a line's first non-space unit, other than a container or a paragraph.
enum MarkdownLeafStart: Equatable {
    case singleLine, excludedParagraph, footnoteDefinition
    case leaf(MarkdownParagraphScanner.OpenLeaf), unsureLeaf(MarkdownParagraphScanner.OpenLeaf)
}

/// How an HTML block (CommonMark §4.6) ends.
enum MarkdownHTMLBlockEnd: Equatable {
    case blankLine, containing([[UInt16]])

    func isEnded(byLineIn units: [UInt16], from start: Int, to end: Int, isBlank: Bool) -> Bool {
        switch self {
        case .blankLine: isBlank
        case let .containing(seqs): seqs.contains { units.containsASCIIFolded($0, from: start, to: end) }
        }
    }
}

extension MarkdownParagraphScanner {
    private static let markdownOpeners = ["```", "~~~", "$$", "<!", "<?", "<script", "<pre", "<style", "<textarea"]
        .map { Array($0.utf16) }
    private static let mdxOpeners = ["```", "~~~", "$$", "<", "{", "import ", "export "].map { Array($0.utf16) }
    private static let htmlCommentOpen = Array("!--".utf16), htmlCommentClose = [Array("-->".utf16)]
    private static let htmlPIClose = [Array("?>".utf16)], htmlCDATAOpen = Array("![CDATA[".utf16)
    private static let htmlCDATAClose = [Array("]]>".utf16)], htmlDeclClose: [[UInt16]] = [[0x3E]]
    private static let rawTextTags: Set<String> = ["script", "pre", "style", "textarea"]
    private static let rawTextClosers = ["</script>", "</pre>", "</style>", "</textarea>"].map { Array($0.utf16) }
    private static let blockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center", "col",
        "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset", "figcaption", "figure",
        "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html",
        "iframe", "legend", "li", "link", "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup",
        "option", "p", "param", "search", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead",
        "title", "tr", "track", "ul",
    ]
    private static let esmKeywords = ["import", "export"].map { Array($0.utf16) }

    /// The leaf block starting at the cursor's next non-space unit, or `nil` for
    /// paragraph text. With `interruptsParagraph`, only blocks that may interrupt a
    /// paragraph count.
    mutating func leafStart(at cur: MarkdownLineCursor, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        let next = cur.nextNonspace, idx = next.offset, end = cur.end
        guard !cur.isIndented, idx < end else { return nil }
        switch units[idx] {
        case 0x23:
            let run = units.runEnd(from: idx, to: end)
            return run - idx <= 6 && (run == end || units[run].isSpaceOrTab) ? .singleLine : nil
        case 0x60, 0x7E, 0x24:
            let marker = units[idx], len = units.runEnd(from: idx, to: end) - idx
            guard len >= (marker == 0x24 ? 2 : 3),
                  marker == 0x7E || !units[(idx + len) ..< end].contains(marker) else { return nil }
            return .leaf(.fence(marker: marker, length: len))
        case 0x2A, 0x2D, 0x5F: return isThematicBreak(from: idx, to: end) ? .singleLine : nil
        case 0x3C: return fileKind == .mdx ? mdxFlowStart(at: idx, lineEnd: end) : htmlStart(
                at: idx,
                to: end,
                interrupts: interruptsParagraph
            )
        case 0x7B: return fileKind == .mdx ? mdxFlowStart(at: idx, lineEnd: end) : nil
        case 0x5B: return definitionStart(at: idx, to: end, interrupts: interruptsParagraph)
        default:
            let isESM = Self.esmKeywords.contains {
                idx + $0.count < end && units[idx + $0.count] == 0x20 && units.hasPrefix($0, at: idx)
            }
            guard fileKind == .mdx, !interruptsParagraph, next.column == 0, isESM else { return nil }
            var bal = MarkdownMDXBalance(mode: .script)
            bal.consumeLine(units, from: idx, to: end)
            return .leaf(.mdx(bal))
        }
    }

    static func startsBlockAfterBlankLine(at contentStart: Int, lineEnd: Int, units: [UInt16],
                                          fileKind: FileKind) -> Bool
    {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind, followsMDXAcrossLines: false)
        return scanner.startsBlock(from: contentStart, to: lineEnd)
    }

    /// Whether the text from `contentStart` to `lineEnd`, as the only text of its line,
    /// would be anything but paragraph text: blank, a setext underline or a table
    /// delimiter row included. A line that is paragraph text only by what ends it, such
    /// as `---\`, `<b>\` or a lone `\`, would change block when that ending goes.
    static func startsBlockOnItsOwn(at contentStart: Int, lineEnd: Int, units: [UInt16], fileKind: FileKind) -> Bool {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind, followsMDXAcrossLines: false)
        return units[contentStart ..< lineEnd].allSatisfy(\.isSpaceOrTab)
            || scanner.startsBlock(from: contentStart, to: lineEnd)
            || scanner.isSetextUnderline(at: scanner.cursor(from: contentStart, to: lineEnd))
            || scanner.looksLikeDelimiterRow(from: contentStart, to: lineEnd)
    }

    private mutating func startsBlock(from start: Int, to end: Int) -> Bool {
        var cur = cursor(from: start, to: end)
        guard let unit = cur.current else { return false }
        return unit == 0x3E || isThematicBreak(from: start, to: end)
            || listItemStart(&cur, interruptsParagraph: false) != nil
            || leafStart(at: cursor(from: start, to: end), interruptsParagraph: false) != nil
    }

    /// Whether the line has something that may open a block running across blank
    /// lines: a fence, a `$$` math block, raw HTML of types 1–5, or in MDX a tag, an
    /// expression or ESM.
    func mayOpenBlockAcrossBlankLines(from start: Int, to end: Int) -> Bool {
        (fileKind == .mdx ? Self.mdxOpeners : Self.markdownOpeners).contains { units.containsASCIIFolded(
            $0,
            from: start,
            to: end
        ) }
    }

    func listItemStart(_ cur: inout MarkdownLineCursor, interruptsParagraph: Bool) -> Int? {
        let next = cur.nextNonspace, markerOff = next.column - cur.column, start = next.offset
        guard !cur.isIndented, let len = Self.listMarkerLength(in: units, at: start, to: cur.end) else { return nil }
        if interruptsParagraph {
            if len > 1, !(len == 2 && units[start] == 0x31) { return nil }
            if !units[(start + len) ..< cur.end].contains(where: { !$0.isSpaceOrTab }) { return nil }
        }
        cur.offset = start + len
        cur.column = next.column + len
        let spacesStart = cur, limit = cur.allowsIndentedCode ? 5 : Int.max
        repeat {
            cur.advance(columns: 1)
        } while cur.column - spacesStart.column < limit && cur.current?.isSpaceOrTab == true
        let spaces = cur.column - spacesStart.column
        if spaces >= limit || spaces < 1 || cur.current == nil {
            cur = spacesStart
            if cur.current?.isSpaceOrTab == true { cur.advance(columns: 1) }
            return markerOff + len + 1
        }
        return markerOff + len + spaces
    }

    /// The length of a `-`, `+`, `*` or 1–9 digit `.`/`)` marker followed by a space, a
    /// tab or the end of the line.
    static func listMarkerLength(in units: [UInt16], at start: Int, to end: Int) -> Int? {
        guard start < end else { return nil }
        let first = units[start], len: Int
        if first.isASCIIDigit {
            let digitsEnd: Int = units[start ..< end].firstIndex { !$0.isASCIIDigit } ?? end
            guard digitsEnd - start <= 9, digitsEnd < end,
                  units[digitsEnd] == 0x2E || units[digitsEnd] == 0x29 else { return nil }
            len = digitsEnd - start + 1
        } else if first == 0x2D || first == 0x2B || first == 0x2A { len = 1 } else { return nil }
        return start + len == end || units[start + len].isSpaceOrTab ? len : nil
    }

    /// Three or more `*`, `-` or `_`, the same character, with only spaces and tabs.
    func isThematicBreak(from idx: Int, to end: Int) -> Bool {
        guard idx < end else { return false }
        let marker = units[idx]
        guard marker == 0x2A || marker == 0x2D || marker == 0x5F else { return false }
        var count = 0
        for unit in units[idx ..< end] {
            if unit == marker { count += 1 } else if !unit.isSpaceOrTab { return false }
        }
        return count >= 3
    }

    func isClosingFence(at cur: MarkdownLineCursor, marker: UInt16, length: Int) -> Bool {
        let start = cur.nextNonspace.offset
        guard !cur.isIndented, start < cur.end, units[start] == marker else { return false }
        let end = units.runEnd(from: start, to: cur.end)
        return end - start >= length && units[end ..< cur.end].allSatisfy(\.isSpaceOrTab)
    }

    func isSetextUnderline(at cur: MarkdownLineCursor) -> Bool {
        let start = cur.nextNonspace.offset
        guard start < cur.end, units[start] == 0x3D || units[start] == 0x2D else { return false }
        return units[units.runEnd(from: start, to: cur.end) ..< cur.end].allSatisfy(\.isSpaceOrTab)
    }

    /// CommonMark §4.7 caps link labels at 999 characters, avoiding O(N^2) EOF scans on unclosed `[`.
    private func definitionStart(at idx: Int, to end: Int, interrupts: Bool) -> MarkdownLeafStart? {
        var cur = idx + 1
        let isFootnote = cur < end && units[cur] == 0x5E
        guard isFootnote || !interrupts else { return nil }
        let limit = isFootnote ? end : min(units.count, idx + 1001)
        var hasLabel = false, lineHasText = true
        while cur < limit, units[cur] != 0x5D {
            switch units[cur] {
            case 0x5B: return nil
            case 0x5C:
                cur += 1
                hasLabel = true
                lineHasText = true
            case 0x0A, 0x0D:
                guard lineHasText else { return nil }
                lineHasText = false
                if units[cur] == 0x0D, cur + 1 < limit, units[cur + 1] == 0x0A { cur += 1 }
            case let unit where !unit.isSpaceOrTab:
                hasLabel = true
                lineHasText = true
            default: break
            }
            cur += 1
        }
        guard hasLabel, cur < limit, cur + 1 < units.count, units[cur + 1] == 0x3A else { return nil }
        return isFootnote ? .footnoteDefinition : .excludedParagraph
    }

    /// CommonMark §4.6 HTML block starts.
    private func htmlStart(at idx: Int, to end: Int, interrupts: Bool) -> MarkdownLeafStart? {
        guard let blockEnd = htmlBlockEnd(at: idx, to: end, interrupts: interrupts) else { return nil }
        return blockEnd != .blankLine && blockEnd.isEnded(byLineIn: units, from: idx, to: end, isBlank: false)
            ? .singleLine : .leaf(.html(blockEnd))
    }

    private func htmlBlockEnd(at idx: Int, to end: Int, interrupts: Bool) -> MarkdownHTMLBlockEnd? {
        let next = idx + 1
        if units
            .containsASCIIFolded(Self.htmlCommentOpen, from: next, to: min(end, next + 3))
        {
            return .containing(Self.htmlCommentClose)
        }
        if next < end, units[next] == 0x3F { return .containing(Self.htmlPIClose) }
        if units
            .containsASCIIFolded(Self.htmlCDATAOpen, from: next, to: min(end, next + 8))
        {
            return .containing(Self.htmlCDATAClose)
        }
        if next + 1 < end, units[next] == 0x21, units[next + 1].isASCIILetter { return .containing(Self.htmlDeclClose) }
        let isClosing = next < end && units[next] == 0x2F, nameStart = isClosing ? next + 1 : next
        guard nameStart < end, units[nameStart].isASCIILetter else { return nil }
        let nameEnd: Int = units[nameStart ..< end]
            .firstIndex { !($0.isASCIILetter || $0.isASCIIDigit || $0 == 0x2D) } ?? end
        let name = String(decoding: units[nameStart ..< nameEnd].map(\.asciiLowercased), as: UTF16.self)
        let after: UInt16? = nameEnd < end ? units[nameEnd] : nil
        let endsName = after == nil || after?.isSpaceOrTab == true || after == 0x3E
        if !isClosing, endsName, Self.rawTextTags.contains(name) { return .containing(Self.rawTextClosers) }
        let selfClose = after == 0x2F && nameEnd + 1 < end && units[nameEnd + 1] == 0x3E
        if endsName || selfClose, Self.blockTags.contains(name) { return .blankLine }
        guard !interrupts, let tagEnd = MarkdownHTMLScanner.tagEnd(
            in: units, afterLessThan: next, to: end, allowsNewline: false,
            findQuote: { units[$1 ..< end].firstIndex(of: $0) }
        ), units.skipSpaces(from: tagEnd, to: end) == end else { return nil }
        return .blankLine
    }

    /// MDX JSX tags and `{…}` expressions with only whitespace between and after them
    /// start a flow block, which may interrupt a paragraph; followed by other text they
    /// are paragraph text. A tag or expression still open at the end of its line is
    /// followed to where it closes only outside containers, where no container prefix
    /// can sit inside it; elsewhere it is an unsure block.
    mutating func mdxFlowStart(at idx: Int, lineEnd: Int) -> MarkdownLeafStart? {
        let limit = (followsMDXAcrossLines && !isInContainer && idx >= mdxLookaheadEnd) ? units.count : lineEnd
        var bal = MarkdownMDXBalance(mode: .markup), cur = idx
        while true {
            let starts = cur < limit && (units[cur] == 0x7B || (units[cur] == 0x3C && cur + 1 < limit && {
                let ch = units[cur + 1]
                return ch.isASCIILetter || ch == 0x2F || ch == 0x3E || ch == 0x5F || ch == 0x24 || ch >= 0x80
            }()))
            guard starts else {
                if cur > lineEnd { mdxLookaheadEnd = cur }
                return nil
            }
            repeat {
                cur = bal.step(units, at: cur, end: limit)
            } while cur < limit && !bal.isBalanced
            guard bal.isBalanced else {
                break
            }
            cur = units.skipSpaces(from: cur, to: limit)
            if cur == limit || units[cur] == 0x0A || units[cur] == 0x0D {
                var first = MarkdownMDXBalance(mode: .markup)
                first.consumeLine(units, from: idx, to: lineEnd)
                return .leaf(.mdx(first))
            }
        }
        var first = MarkdownMDXBalance(mode: .markup)
        first.consumeLine(units, from: idx, to: lineEnd)
        return .unsureLeaf(.mdx(first))
    }

    /// The cell count of a GFM delimiter row: cells of `:?-+:?` between optional outer
    /// `|`s, with a `|` or `:` somewhere; `nil` for any other line.
    func delimiterRowCellCount(from start: Int, to end: Int) -> Int? {
        let row = units[start ..< end]
        guard row.contains(0x7C) || row.contains(0x3A) else { return nil }
        var cells = row.split(separator: 0x7C, omittingEmptySubsequences: false)
        if cells.first?.allSatisfy(\.isSpaceOrTab) == true { cells.removeFirst() }
        if cells.last?.allSatisfy(\.isSpaceOrTab) == true { cells.removeLast() }
        let ok = !cells.isEmpty && cells.allSatisfy { cell in
            let tEnd: Int = cell.lastIndex { !$0.isSpaceOrTab }.map { $0 + 1 } ?? cell.startIndex
            var trim = cell[cell.startIndex ..< tEnd].drop(while: \.isSpaceOrTab)
            if trim.first == 0x3A { trim = trim.dropFirst() }
            if trim.last == 0x3A { trim = trim.dropLast() }
            return !trim.isEmpty && trim.allSatisfy { $0 == 0x2D }
        }
        return ok ? cells.count : nil
    }

    /// Only `|`, `:`, `-` and whitespace, with a `-` and a `|` or `:`: a row a delimiter
    /// row may be read from.
    func looksLikeDelimiterRow(from start: Int, to end: Int) -> Bool {
        var hasDash = false, hasPipeOrColon = false
        for unit in units[start ..< end] {
            switch unit {
            case 0x2D: hasDash = true
            case 0x7C, 0x3A: hasPipeOrColon = true
            case 0x20, 0x09: break
            default: return false
            }
        }
        return hasDash && hasPipeOrColon
    }

    /// The cells of a table header row: split at each `|` not escaped by a backslash,
    /// code spans included, without empty outer cells. `nil` for a row with no text.
    func tableRowCellCount(from start: Int, to end: Int, appendingBackslash: Bool = false) -> Int? {
        var firstPipe = -1, lastPipe = -1, pipeCount = 0, idx = start
        while idx < end {
            if units[idx] == 0x5C {
                idx += 2
                continue
            }
            if units[idx] == 0x7C {
                if firstPipe < 0 { firstPipe = idx }
                lastPipe = idx
                pipeCount += 1
            }
            idx += 1
        }
        let trimEnd: Int = units[start ..< end].lastIndex { !$0.isSpaceOrTab }.map { $0 + 1 } ?? start
        guard trimEnd > start else { return nil }
        var count = pipeCount + 1 - (firstPipe == start ? 1 : 0)
        if !appendingBackslash, lastPipe == trimEnd - 1, lastPipe != start || pipeCount > 1 { count -= 1 }
        return count > 0 ? count : nil
    }
}
