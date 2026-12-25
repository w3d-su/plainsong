import Foundation

enum MarkdownHTMLBlockEnd: Equatable {
    case blankLine
    case containing([[UInt16]])

    func isEnded(byLineIn units: [UInt16], from start: Int, to end: Int, isBlank: Bool) -> Bool {
        switch self {
        case .blankLine: isBlank
        case let .containing(sequences):
            sequences.contains { MarkdownParagraphScanner.contains($0, in: units, from: start, to: end) }
        }
    }
}

extension MarkdownParagraphScanner {
    private static let htmlCommentOpen = Array("!--".utf16)
    private static let htmlCommentClose = [Array("-->".utf16)]
    private static let htmlPIClose = [Array("?>".utf16)]
    private static let htmlCDATAOpen = Array("![CDATA[".utf16)
    private static let htmlCDATAClose = [Array("]]>".utf16)]
    private static let htmlDeclClose = [[MarkdownUnit.greaterThan]]
    private static let rawTextTags: Set<String> = ["script", "pre", "style", "textarea"]
    private static let rawTextClosers = ["</script>", "</pre>", "</style>", "</textarea>"].map { Array($0.utf16) }
    private static let blockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center",
        "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset",
        "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5",
        "h6", "head", "header", "hr", "html", "iframe", "legend", "li", "link", "main", "menu",
        "menuitem", "nav", "noframes", "ol", "optgroup", "option", "p", "param", "search", "section",
        "summary", "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul",
    ]
    private static let esmKeywords = ["import", "export"].map { Array($0.utf16) }

    func htmlStart(at index: Int, to end: Int, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        guard let blockEnd = htmlBlockEnd(at: index, to: end, interruptsParagraph: interruptsParagraph)
        else { return nil }
        if blockEnd != .blankLine, blockEnd.isEnded(byLineIn: units, from: index, to: end, isBlank: false) {
            return .singleLine
        }
        return .leaf(.html(blockEnd))
    }

    private func htmlBlockEnd(at index: Int, to end: Int, interruptsParagraph: Bool) -> MarkdownHTMLBlockEnd? {
        let next = index + 1
        if Self.contains(Self.htmlCommentOpen, in: units, from: next, to: min(end, next + 3)) {
            return .containing(Self.htmlCommentClose)
        }
        if next < end, units[next] == MarkdownUnit.question { return .containing(Self.htmlPIClose) }
        if Self.contains(Self.htmlCDATAOpen, in: units, from: next, to: min(end, next + 8)) {
            return .containing(Self.htmlCDATAClose)
        }
        if next + 1 < end, units[next] == MarkdownUnit.exclamation, MarkdownUnit.isASCIILetter(units[next + 1]) {
            return .containing(Self.htmlDeclClose)
        }
        let isClosing = next < end && units[next] == MarkdownUnit.slash
        let nameStart = isClosing ? next + 1 : next
        guard nameStart < end, MarkdownUnit.isASCIILetter(units[nameStart]) else { return nil }
        var nameEnd = nameStart
        while nameEnd < end, Self.isTagNameUnit(units[nameEnd]) {
            nameEnd += 1
        }
        let name = String(decoding: units[nameStart ..< nameEnd].map(MarkdownUnit.lowercased), as: UTF16.self)
        let after: UInt16? = nameEnd < end ? units[nameEnd] : nil
        let endsName = after == nil || MarkdownUnit.isSpaceOrTab(after) || after == MarkdownUnit.greaterThan
        if !isClosing, endsName, Self.rawTextTags.contains(name) { return .containing(Self.rawTextClosers) }
        let selfClosing = after == MarkdownUnit.slash && nameEnd + 1 < end && units[nameEnd + 1] == MarkdownUnit
            .greaterThan
        if endsName || selfClosing, Self.blockTags.contains(name) { return .blankLine }
        guard !interruptsParagraph, isCompleteTagLine(from: index, to: end) else { return nil }
        return .blankLine
    }

    private func isCompleteTagLine(from index: Int, to end: Int) -> Bool {
        var cursor = index + 1
        let isClosing = cursor < end && units[cursor] == MarkdownUnit.slash
        if isClosing { cursor += 1 }
        guard cursor < end, MarkdownUnit.isASCIILetter(units[cursor]) else { return false }
        while cursor < end, Self.isTagNameUnit(units[cursor]) {
            cursor += 1
        }
        if isClosing {
            cursor = skipSpaces(from: cursor, to: end)
            return cursor < end && units[cursor] == MarkdownUnit
                .greaterThan && skipSpaces(from: cursor + 1, to: end) == end
        }
        while true {
            let spacesStart = cursor
            cursor = skipSpaces(from: cursor, to: end)
            guard cursor < end else { return false }
            if units[cursor] == MarkdownUnit.greaterThan { return skipSpaces(from: cursor + 1, to: end) == end }
            if units[cursor] == MarkdownUnit.slash {
                return cursor + 1 < end && units[cursor + 1] == MarkdownUnit.greaterThan && skipSpaces(
                    from: cursor + 2,
                    to: end
                ) == end
            }
            guard cursor > spacesStart, let attrEnd = attributeEnd(at: cursor, to: end) else { return false }
            cursor = attrEnd
        }
    }

    private func attributeEnd(at start: Int, to end: Int) -> Int? {
        let first = units[start]
        guard MarkdownUnit.isASCIILetter(first) || first == MarkdownUnit.underscore || first == MarkdownUnit.colon
        else { return nil }
        var cursor = start + 1
        while cursor < end, Self.isAttributeNameUnit(units[cursor]) {
            cursor += 1
        }
        var valStart = skipSpaces(from: cursor, to: end)
        guard valStart < end, units[valStart] == MarkdownUnit.equals else { return cursor }
        valStart = skipSpaces(from: valStart + 1, to: end)
        guard valStart < end else { return nil }
        let quote = units[valStart]
        if quote == MarkdownUnit.quote || quote == MarkdownUnit.apostrophe {
            var close = valStart + 1
            while close < end, units[close] != quote {
                close += 1
            }
            return close < end ? close + 1 : nil
        }
        var valEnd = valStart
        while valEnd < end, !MarkdownUnit.isSpaceOrTab(units[valEnd]),
              !Self.endsUnquotedValue(units[valEnd])
        {
            valEnd += 1
        }
        return valEnd > valStart ? valEnd : nil
    }

    static func isTagNameUnit(_ unit: UInt16) -> Bool {
        MarkdownUnit.isASCIILetter(unit) || MarkdownUnit.isASCIIDigit(unit) || unit == MarkdownUnit.dash
    }

    static func isAttributeNameUnit(_ unit: UInt16) -> Bool {
        isTagNameUnit(unit) || unit == MarkdownUnit.underscore || unit == MarkdownUnit.dot || unit == MarkdownUnit.colon
    }

    static func endsUnquotedValue(_ unit: UInt16) -> Bool {
        unit == MarkdownUnit.quote || unit == MarkdownUnit.apostrophe || unit == MarkdownUnit.equals
            || unit == MarkdownUnit.lessThan || unit == MarkdownUnit.greaterThan || unit == MarkdownUnit.backtick
    }

    // MARK: - MDX flow & ESM

    mutating func mdxFlowStart(at index: Int, lineEnd: Int) -> MarkdownLeafStart? {
        let canLookAhead = followsMDXAcrossLines && !isInContainer && index >= mdxLookaheadEnd
        let limit = canLookAhead ? units.count : lineEnd
        var balance = MarkdownMDXBalance(mode: .markup)
        var cursor = index
        while true {
            guard startsMDXConstruct(at: cursor, limit: limit) else {
                if cursor > lineEnd { mdxLookaheadEnd = cursor }
                return nil
            }
            repeat {
                cursor = balance.step(units, at: cursor, end: limit)
            } while cursor < limit && !balance.isBalanced
            guard balance.isBalanced else {
                break
            }
            cursor = skipSpaces(from: cursor, to: limit)
            if cursor == limit || units[cursor] == MarkdownUnit.lineFeed || units[cursor] == MarkdownUnit
                .carriageReturn
            {
                var firstLine = MarkdownMDXBalance(mode: .markup)
                firstLine.consumeLine(units, from: index, to: lineEnd)
                return .leaf(.mdx(firstLine))
            }
        }
        var firstLine = MarkdownMDXBalance(mode: .markup)
        firstLine.consumeLine(units, from: index, to: lineEnd)
        return .unsureLeaf(.mdx(firstLine))
    }

    private func startsMDXConstruct(at index: Int, limit: Int) -> Bool {
        guard index < limit else { return false }
        if units[index] == MarkdownUnit.openBrace { return true }
        guard units[index] == MarkdownUnit.lessThan, index + 1 < limit else { return false }
        let next = units[index + 1]
        return MarkdownUnit.isASCIILetter(next) || next == MarkdownUnit.slash || next == MarkdownUnit.greaterThan
            || next == MarkdownUnit.underscore || next == MarkdownUnit.dollar || next >= 0x80
    }

    func isESMStart(at index: Int, to end: Int) -> Bool {
        Self.esmKeywords.contains { kw in
            let after = index + kw.count
            return after < end && units[after] == MarkdownUnit.space && units[index ..< after].elementsEqual(kw)
        }
    }

    // MARK: - GFM tables

    func delimiterRowCellCount(from start: Int, to end: Int) -> Int? {
        let row = units[start ..< end]
        guard row.contains(MarkdownUnit.pipe) || row.contains(MarkdownUnit.colon) else { return nil }
        var cells = row.split(separator: MarkdownUnit.pipe, omittingEmptySubsequences: false)
        if cells.first?.allSatisfy(MarkdownUnit.isSpaceOrTab) == true { cells.removeFirst() }
        if cells.last?.allSatisfy(MarkdownUnit.isSpaceOrTab) == true { cells.removeLast() }
        let valid = !cells.isEmpty && cells.allSatisfy { cell in
            var trimmed = cell.drop(while: MarkdownUnit.isSpaceOrTab)
            while let last = trimmed.last, MarkdownUnit.isSpaceOrTab(last) {
                trimmed = trimmed.dropLast()
            }
            if trimmed.first == MarkdownUnit.colon { trimmed = trimmed.dropFirst() }
            if trimmed.last == MarkdownUnit.colon { trimmed = trimmed.dropLast() }
            return !trimmed.isEmpty && trimmed.allSatisfy { $0 == MarkdownUnit.dash }
        }
        return valid ? cells.count : nil
    }

    func looksLikeDelimiterRow(from start: Int, to end: Int) -> Bool {
        var hasDash = false; var hasPipeOrColon = false
        for unit in units[start ..< end] {
            switch unit {
            case MarkdownUnit.dash: hasDash = true
            case MarkdownUnit.pipe, MarkdownUnit.colon: hasPipeOrColon = true
            case MarkdownUnit.space, MarkdownUnit.tab: break
            default: return false
            }
        }
        return hasDash && hasPipeOrColon
    }

    func tableRowCellCount(from start: Int, to end: Int, appendingBackslash: Bool = false) -> Int? {
        var firstPipe = -1; var lastPipe = -1; var pipeCount = 0
        var idx = start
        while idx < end {
            if units[idx] == MarkdownUnit.backslash { idx += 2; continue }
            if units[idx] == MarkdownUnit.pipe {
                if firstPipe < 0 { firstPipe = idx }
                lastPipe = idx; pipeCount += 1
            }
            idx += 1
        }
        var trimmedEnd = end
        while trimmedEnd > start, MarkdownUnit.isSpaceOrTab(units[trimmedEnd - 1]) {
            trimmedEnd -= 1
        }
        guard trimmedEnd > start else { return nil }
        var count = pipeCount + 1
        if firstPipe == start { count -= 1 }
        if !appendingBackslash, lastPipe == trimmedEnd - 1, lastPipe != start || pipeCount > 1 { count -= 1 }
        return count > 0 ? count : nil
    }
}
