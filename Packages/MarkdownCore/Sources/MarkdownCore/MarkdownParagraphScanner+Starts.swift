import Foundation

/// What starts at a line's first non-space unit, other than a container or a paragraph.
enum MarkdownLeafStart: Equatable {
    /// A block that ends on its own line: an ATX heading, a thematic break, or an HTML
    /// block whose end is on the line.
    case singleLine
    case leaf(MarkdownParagraphScanner.OpenLeaf)
    /// A block the preview may read otherwise: an MDX tag or expression the scanner does
    /// not follow to its end.
    case unsureLeaf(MarkdownParagraphScanner.OpenLeaf)
    /// A link reference definition, followed like a paragraph but never converted.
    case excludedParagraph
    /// A GFM footnote definition: a container, which the scanner follows as a paragraph
    /// it never converts and then trusts no more.
    case footnoteDefinition
}

extension MarkdownParagraphScanner {
    /// The leaf block starting at the cursor's next non-space unit, or `nil` for
    /// paragraph text. With `interruptsParagraph`, only blocks that may interrupt a
    /// paragraph count.
    func leafStart(at cursor: MarkdownLineCursor, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        let next = cursor.nextNonspace
        let index = next.offset
        guard !cursor.isIndented, index < cursor.end else { return nil }
        let end = cursor.end
        switch units[index] {
        case MarkdownUnit.hash:
            return isATXHeading(at: index, to: end) ? .singleLine : nil
        case MarkdownUnit.backtick, MarkdownUnit.tilde, MarkdownUnit.dollar:
            return fenceStart(at: index, to: end)
        case MarkdownUnit.asterisk, MarkdownUnit.dash, MarkdownUnit.underscore:
            return isThematicBreak(from: index, to: end) ? .singleLine : nil
        case MarkdownUnit.lessThan:
            return fileKind == .mdx
                ? mdxFlowStart(at: index, lineEnd: end)
                : htmlStart(at: index, to: end, interruptsParagraph: interruptsParagraph)
        case MarkdownUnit.openBrace:
            return fileKind == .mdx ? mdxFlowStart(at: index, lineEnd: end) : nil
        case MarkdownUnit.openBracket:
            return definitionStart(at: index, to: end, interruptsParagraph: interruptsParagraph)
        default:
            // ESM starts at a line's first column, outside containers, and never
            // interrupts a paragraph.
            guard fileKind == .mdx, !interruptsParagraph, next.column == 0, isESMStart(at: index, to: end) else {
                return nil
            }
            var balance = MarkdownMDXBalance(mode: .script)
            balance.consumeLine(units, from: index, to: end)
            return .leaf(.mdx(balance))
        }
    }

    /// Whether paragraph text starting at `contentStart` would start some other block
    /// once a blank line separates it from the text above: a block quote, any list item,
    /// HTML, a definition, and the rest of `leafStart`. Breaking a paragraph there would
    /// change more than the paragraph.
    static func startsBlockAfterBlankLine(
        at contentStart: Int,
        lineEnd: Int,
        units: [UInt16],
        fileKind: FileKind
    ) -> Bool {
        MarkdownParagraphScanner(units: units, fileKind: fileKind, followsMDXAcrossLines: false)
            .startsBlockAfterBlankLine(at: contentStart, lineEnd: lineEnd)
    }

    func startsBlockAfterBlankLine(at contentStart: Int, lineEnd: Int) -> Bool {
        var cursor = makeCursor(from: contentStart, to: lineEnd)
        guard let unit = cursor.current else { return false }
        if unit == MarkdownUnit.greaterThan || isThematicBreak(from: contentStart, to: lineEnd) {
            return true
        }
        if listItemStart(&cursor, interruptsParagraph: false) != nil {
            return true
        }
        return leafStart(at: makeCursor(from: contentStart, to: lineEnd), interruptsParagraph: false) != nil
    }

    /// Whether the text from `contentStart` to `lineEnd`, as the only text of its line,
    /// would be anything but paragraph text: blank, a setext underline or a table
    /// delimiter row included. A line that is paragraph text only by what ends it, such
    /// as `---\`, `<b>\` or a lone `\`, would change block when that ending goes.
    static func startsBlockOnItsOwn(at contentStart: Int, lineEnd: Int, units: [UInt16], fileKind: FileKind) -> Bool {
        let scanner = MarkdownParagraphScanner(units: units, fileKind: fileKind, followsMDXAcrossLines: false)
        if units[contentStart ..< lineEnd].allSatisfy(MarkdownUnit.isSpaceOrTab)
            || scanner.startsBlockAfterBlankLine(at: contentStart, lineEnd: lineEnd)
        {
            return true
        }
        let cursor = scanner.makeCursor(from: contentStart, to: lineEnd)
        return scanner.isSetextUnderline(at: cursor)
            || scanner.looksLikeDelimiterRow(from: contentStart, to: lineEnd)
    }

    /// Whether the line has something that may open a block running across blank
    /// lines: a fence, a `$$` math block, raw HTML of types 1–5, or in MDX a tag, an
    /// expression or ESM.
    func mayOpenBlockAcrossBlankLines(from start: Int, to end: Int) -> Bool {
        let openers = fileKind == .mdx ? Self.mdxSpanningOpeners : Self.markdownSpanningOpeners
        return openers.contains { Self.contains($0, in: units, from: start, to: end) }
    }

    private static let markdownSpanningOpeners = [
        "```", "~~~", "$$", "<!", "<?", "<script", "<pre", "<style", "<textarea",
    ].map { Array($0.utf16) }
    private static let mdxSpanningOpeners = ["```", "~~~", "$$", "<", "{", "import ", "export "].map { Array($0.utf16) }

    // MARK: - Containers

    /// Consumes a list marker and its spacing (CommonMark §5.2, as commonmark.js's
    /// `parseListMarker`) and returns the item's content indentation, or `nil` with the
    /// cursor unchanged. When it would interrupt a paragraph, a bullet needs text after
    /// it and an ordered marker must be `1`.
    func listItemStart(_ cursor: inout MarkdownLineCursor, interruptsParagraph: Bool) -> Int? {
        let markerOffset = cursor.indent
        let start = cursor.nextNonspace.offset
        guard !cursor.isIndented, let markerLength = listMarkerLength(at: start, to: cursor.end) else { return nil }
        if interruptsParagraph {
            if markerLength > 1, !isOrderedMarkerOne(at: start, length: markerLength) {
                return nil
            }
            if !units[(start + markerLength) ..< cursor.end].contains(where: { !MarkdownUnit.isSpaceOrTab($0) }) {
                return nil
            }
        }
        cursor.advanceToNextNonspace()
        cursor.advance(characters: markerLength)
        let spacesStart = cursor
        // Without indented code (MDX), all the spacing belongs to the marker.
        let spaceLimit = cursor.allowsIndentedCode ? 5 : Int.max
        repeat {
            cursor.advance(columns: 1)
        } while cursor.column - spacesStart.column < spaceLimit && MarkdownUnit.isSpaceOrTab(cursor.current)
        let spaces = cursor.column - spacesStart.column
        if spaces >= spaceLimit || spaces < 1 || cursor.current == nil {
            // Content indented five or more columns is indented code; it starts one
            // column past the marker, as does the content of an item that starts blank.
            cursor = spacesStart
            if MarkdownUnit.isSpaceOrTab(cursor.current) {
                cursor.advance(columns: 1)
            }
            return markerOffset + markerLength + 1
        }
        return markerOffset + markerLength + spaces
    }

    /// The length of a `-`, `+`, `*` or 1–9 digit `.`/`)` marker followed by a space, a
    /// tab or the end of the line.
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

    private func isOrderedMarkerOne(at start: Int, length: Int) -> Bool {
        let digits = units[start ..< start + length - 1]
        return digits.last == 0x31 && digits.dropLast().allSatisfy { $0 == 0x30 }
    }

    // MARK: - Leaves

    private func isATXHeading(at index: Int, to end: Int) -> Bool {
        var level = 0
        while index + level < end, units[index + level] == MarkdownUnit.hash {
            level += 1
        }
        guard level <= 6 else { return false }
        return index + level == end || MarkdownUnit.isSpaceOrTab(units[index + level])
    }

    /// Three or more `*`, `-` or `_`, the same character, with only spaces and tabs.
    func isThematicBreak(from index: Int, to end: Int) -> Bool {
        guard index < end else { return false }
        let marker = units[index]
        guard marker == MarkdownUnit.asterisk || marker == MarkdownUnit.dash || marker == MarkdownUnit.underscore else {
            return false
        }
        var count = 0
        for unit in units[index ..< end] {
            if unit == marker {
                count += 1
            } else if !MarkdownUnit.isSpaceOrTab(unit) {
                return false
            }
        }
        return count >= 3
    }

    /// A code fence (three or more `` ` `` or `~`) or a remark-math `$$` fence (two or
    /// more `$`). A backtick fence's info string has no backtick, a math fence's no `$`:
    /// `$$x$$` on one line is inline math.
    private func fenceStart(at index: Int, to end: Int) -> MarkdownLeafStart? {
        let marker = units[index]
        var length = 0
        while index + length < end, units[index + length] == marker {
            length += 1
        }
        let minimum = marker == MarkdownUnit.dollar ? 2 : 3
        guard length >= minimum else { return nil }
        if marker != MarkdownUnit.tilde, units[(index + length) ..< end].contains(marker) {
            return nil
        }
        return .leaf(.fence(marker: marker, length: length))
    }

    func isClosingFence(at cursor: MarkdownLineCursor, marker: UInt16, length: Int) -> Bool {
        guard !cursor.isIndented else { return false }
        var index = cursor.nextNonspace.offset
        var run = 0
        while index < cursor.end, units[index] == marker {
            run += 1
            index += 1
        }
        return run >= length && units[index ..< cursor.end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    func isSetextUnderline(at cursor: MarkdownLineCursor) -> Bool {
        let start = cursor.nextNonspace.offset
        guard let marker = cursor.unit(at: start),
              marker == MarkdownUnit.equals || marker == MarkdownUnit.dash
        else { return false }
        var index = start
        while index < cursor.end, units[index] == marker {
            index += 1
        }
        return units[index ..< cursor.end].allSatisfy(MarkdownUnit.isSpaceOrTab)
    }

    /// `[label]:` starts a link reference definition, `[^label]:` a footnote
    /// definition. Only the footnote form interrupts a paragraph. A link reference
    /// definition's label may go on over the lines after it, up to a blank line
    /// (CommonMark §4.7). They are read as they are in the source, container prefixes
    /// included, which can only find a definition where there is none.
    private func definitionStart(at index: Int, to end: Int, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        var cursor = index + 1
        let isFootnote = cursor < end && units[cursor] == MarkdownUnit.caret
        guard isFootnote || !interruptsParagraph else { return nil }
        let limit = isFootnote ? end : units.count
        var hasLabel = false
        var lineHasText = true
        while cursor < limit, units[cursor] != MarkdownUnit.closeBracket {
            switch units[cursor] {
            case MarkdownUnit.openBracket:
                return nil
            case MarkdownUnit.backslash:
                cursor += 1
                hasLabel = true
                lineHasText = true
            case MarkdownUnit.lineFeed, MarkdownUnit.carriageReturn:
                guard lineHasText else { return nil }
                lineHasText = false
                if units[cursor] == MarkdownUnit.carriageReturn, cursor + 1 < limit,
                   units[cursor + 1] == MarkdownUnit.lineFeed
                {
                    cursor += 1
                }
            case let unit where !MarkdownUnit.isSpaceOrTab(unit):
                hasLabel = true
                lineHasText = true
            default:
                break
            }
            cursor += 1
        }
        guard hasLabel, cursor + 1 < limit, units[cursor + 1] == MarkdownUnit.colon else { return nil }
        return isFootnote ? .footnoteDefinition : .excludedParagraph
    }

    func skipSpaces(from start: Int, to end: Int) -> Int {
        var cursor = start
        while cursor < end, MarkdownUnit.isSpaceOrTab(units[cursor]) {
            cursor += 1
        }
        return cursor
    }

    /// Whether `sequence` occurs in `units[start ..< end]`, ASCII letters compared
    /// case-insensitively.
    static func contains(_ sequence: [UInt16], in units: [UInt16], from start: Int, to end: Int) -> Bool {
        guard !sequence.isEmpty, end - start >= sequence.count else { return false }
        let first = MarkdownUnit.lowercased(sequence[0])
        for offset in start ... (end - sequence.count) where MarkdownUnit.lowercased(units[offset]) == first {
            var matches = true
            for (index, unit) in sequence.enumerated().dropFirst()
                where MarkdownUnit.lowercased(units[offset + index]) != MarkdownUnit.lowercased(unit)
            {
                matches = false
                break
            }
            if matches { return true }
        }
        return false
    }
}
