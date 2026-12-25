import Foundation

enum MarkdownLeafStart: Equatable {
    case singleLine
    case leaf(MarkdownParagraphScanner.OpenLeaf)
    case unsureLeaf(MarkdownParagraphScanner.OpenLeaf)
    case excludedParagraph
    case footnoteDefinition
}

extension MarkdownParagraphScanner {
    private static let markdownSpanningOpeners = [
        "```", "~~~", "$$", "<!", "<?", "<script", "<pre", "<style", "<textarea",
    ].map { Array($0.utf16) }
    private static let mdxSpanningOpeners = ["```", "~~~", "$$", "<", "{", "import ", "export "].map { Array($0.utf16) }

    mutating func leafStart(at cursor: MarkdownLineCursor, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        let next = cursor.nextNonspace
        let index = next.offset
        guard !cursor.isIndented, index < cursor.end else { return nil }
        let end = cursor.end
        switch units[index] {
        case MarkdownUnit.hash: return isATXHeading(at: index, to: end) ? .singleLine : nil
        case MarkdownUnit.backtick, MarkdownUnit.tilde, MarkdownUnit.dollar: return fenceStart(at: index, to: end)
        case MarkdownUnit.asterisk, MarkdownUnit.dash, MarkdownUnit.underscore:
            return isThematicBreak(from: index, to: end) ? .singleLine : nil
        case MarkdownUnit.lessThan:
            return fileKind == .mdx ? mdxFlowStart(at: index, lineEnd: end) : htmlStart(
                at: index,
                to: end,
                interruptsParagraph: interruptsParagraph
            )
        case MarkdownUnit.openBrace: return fileKind == .mdx ? mdxFlowStart(at: index, lineEnd: end) : nil
        case MarkdownUnit.openBracket: return definitionStart(
                at: index,
                to: end,
                interruptsParagraph: interruptsParagraph
            )
        default:
            guard fileKind == .mdx, !interruptsParagraph, next.column == 0,
                  isESMStart(at: index, to: end) else { return nil }
            var balance = MarkdownMDXBalance(mode: .script)
            balance.consumeLine(units, from: index, to: end)
            return .leaf(.mdx(balance))
        }
    }

    static func startsBlockAfterBlankLine(at contentStart: Int, lineEnd: Int, units: [UInt16],
                                          fileKind: FileKind) -> Bool
    {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind, followsMDXAcrossLines: false)
        return scanner.startsBlockAfterBlankLine(at: contentStart, lineEnd: lineEnd)
    }

    mutating func startsBlockAfterBlankLine(at contentStart: Int, lineEnd: Int) -> Bool {
        var cursor = makeCursor(from: contentStart, to: lineEnd)
        guard let unit = cursor.current else { return false }
        if unit == MarkdownUnit.greaterThan || isThematicBreak(from: contentStart, to: lineEnd) { return true }
        if listItemStart(&cursor, interruptsParagraph: false) != nil { return true }
        return leafStart(at: makeCursor(from: contentStart, to: lineEnd), interruptsParagraph: false) != nil
    }

    static func startsBlockOnItsOwn(at contentStart: Int, lineEnd: Int, units: [UInt16], fileKind: FileKind) -> Bool {
        var scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind, followsMDXAcrossLines: false)
        if units[contentStart ..< lineEnd].allSatisfy(MarkdownUnit.isSpaceOrTab)
            || scanner.startsBlockAfterBlankLine(at: contentStart, lineEnd: lineEnd)
        { return true }
        return scanner.isSetextUnderline(at: scanner.makeCursor(from: contentStart, to: lineEnd))
            || scanner.looksLikeDelimiterRow(from: contentStart, to: lineEnd)
    }

    func mayOpenBlockAcrossBlankLines(from start: Int, to end: Int) -> Bool {
        (fileKind == .mdx ? Self.mdxSpanningOpeners : Self.markdownSpanningOpeners)
            .contains { Self.contains($0, in: units, from: start, to: end) }
    }

    func listItemStart(_ cursor: inout MarkdownLineCursor, interruptsParagraph: Bool) -> Int? {
        let markerOffset = cursor.indent
        let start = cursor.nextNonspace.offset
        guard !cursor.isIndented, let markerLength = listMarkerLength(at: start, to: cursor.end) else { return nil }
        if interruptsParagraph {
            if markerLength > 1, !(markerLength == 2 && units[start] == 0x31) { return nil }
            if !units[(start + markerLength) ..< cursor.end]
                .contains(where: { !MarkdownUnit.isSpaceOrTab($0) }) { return nil }
        }
        cursor.advanceToNextNonspace()
        cursor.advance(characters: markerLength)
        let spacesStart = cursor
        let spaceLimit = cursor.allowsIndentedCode ? 5 : Int.max
        repeat {
            cursor.advance(columns: 1)
        } while cursor.column - spacesStart.column < spaceLimit && MarkdownUnit
            .isSpaceOrTab(cursor.current)
        let spaces = cursor.column - spacesStart.column
        if spaces >= spaceLimit || spaces < 1 || cursor.current == nil {
            cursor = spacesStart
            if MarkdownUnit.isSpaceOrTab(cursor.current) { cursor.advance(columns: 1) }
            return markerOffset + markerLength + 1
        }
        return markerOffset + markerLength + spaces
    }

    private func listMarkerLength(at start: Int, to end: Int) -> Int? {
        let first = units[start]
        var length = 1
        if MarkdownUnit.isASCIIDigit(first) {
            while start + length < end, MarkdownUnit.isASCIIDigit(units[start + length]) {
                length += 1
            }
            guard length <= 9, start + length < end,
                  units[start + length] == MarkdownUnit.dot || units[start + length] == MarkdownUnit.closeParen
            else { return nil }
            length += 1
        } else if first != MarkdownUnit.dash, first != MarkdownUnit.plus, first != MarkdownUnit.asterisk {
            return nil
        }
        let after = start + length
        return after == end || MarkdownUnit.isSpaceOrTab(units[after]) ? length : nil
    }

    private func isATXHeading(at index: Int, to end: Int) -> Bool {
        var level = 0
        while index + level < end, units[index + level] == MarkdownUnit.hash {
            level += 1
        }
        return level <= 6 && (index + level == end || MarkdownUnit.isSpaceOrTab(units[index + level]))
    }

    func isThematicBreak(from index: Int, to end: Int) -> Bool {
        guard index < end else { return false }
        let marker = units[index]
        guard marker == MarkdownUnit.asterisk || marker == MarkdownUnit.dash || marker == MarkdownUnit.underscore
        else { return false }
        var count = 0
        for unit in units[index ..< end] {
            if unit == marker { count += 1 } else if !MarkdownUnit.isSpaceOrTab(unit) { return false }
        }
        return count >= 3
    }

    private func fenceStart(at index: Int, to end: Int) -> MarkdownLeafStart? {
        let marker = units[index]
        var length = 0
        while index + length < end, units[index + length] == marker {
            length += 1
        }
        guard length >= (marker == MarkdownUnit.dollar ? 2 : 3) else { return nil }
        if marker != MarkdownUnit.tilde, units[(index + length) ..< end].contains(marker) { return nil }
        return .leaf(.fence(marker: marker, length: length))
    }

    func isClosingFence(at cursor: MarkdownLineCursor, marker: UInt16, length: Int) -> Bool {
        guard !cursor.isIndented else { return false }
        var idx = cursor.nextNonspace.offset
        var run = 0
        while idx < cursor.end, units[idx] == marker {
            run += 1; idx += 1
        }
        return run >= length && units[idx ..< cursor.end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    func isSetextUnderline(at cursor: MarkdownLineCursor) -> Bool {
        let start = cursor.nextNonspace.offset
        guard let marker = cursor.unit(at: start),
              marker == MarkdownUnit.equals || marker == MarkdownUnit.dash else { return false }
        var idx = start
        while idx < cursor.end, units[idx] == marker {
            idx += 1
        }
        return units[idx ..< cursor.end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    /// CommonMark §4.7 caps link labels at 999 characters, avoiding O(N^2) EOF scans on unclosed `[`.
    private func definitionStart(at index: Int, to end: Int, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        var cursor = index + 1
        let isFootnote = cursor < end && units[cursor] == MarkdownUnit.caret
        guard isFootnote || !interruptsParagraph else { return nil }
        let limit = isFootnote ? end : min(units.count, index + 1001)
        var hasLabel = false
        var lineHasText = true
        while cursor < limit, units[cursor] != MarkdownUnit.closeBracket {
            switch units[cursor] {
            case MarkdownUnit.openBracket: return nil
            case MarkdownUnit.backslash: cursor += 1; hasLabel = true; lineHasText = true
            case MarkdownUnit.lineFeed, MarkdownUnit.carriageReturn:
                guard lineHasText else { return nil }
                lineHasText = false
                if units[cursor] == MarkdownUnit.carriageReturn, cursor + 1 < limit,
                   units[cursor + 1] == MarkdownUnit.lineFeed { cursor += 1 }
            case let unit where !MarkdownUnit.isSpaceOrTab(unit): hasLabel = true; lineHasText = true
            default: break
            }
            cursor += 1
        }
        guard hasLabel, cursor < limit, cursor + 1 < units.count,
              units[cursor + 1] == MarkdownUnit.colon else { return nil }
        return isFootnote ? .footnoteDefinition : .excludedParagraph
    }

    func skipSpaces(from start: Int, to end: Int) -> Int {
        var cursor = start
        while cursor < end, MarkdownUnit.isSpaceOrTab(units[cursor]) {
            cursor += 1
        }
        return cursor
    }

    static func contains(_ sequence: [UInt16], in units: [UInt16], from start: Int, to end: Int) -> Bool {
        guard !sequence.isEmpty, end - start >= sequence.count else { return false }
        let first = MarkdownUnit.lowercased(sequence[0])
        for offset in start ... (end - sequence.count) where MarkdownUnit.lowercased(units[offset]) == first {
            var ok = true
            for idx in 1 ..< sequence.count
                where MarkdownUnit.lowercased(units[offset + idx]) != MarkdownUnit.lowercased(sequence[idx])
            {
                ok = false; break
            }
            if ok { return true }
        }
        return false
    }
}
