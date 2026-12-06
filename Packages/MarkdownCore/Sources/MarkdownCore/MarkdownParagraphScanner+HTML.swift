import Foundation

/// How an HTML block (CommonMark §4.6) ends.
enum MarkdownHTMLBlockEnd: Equatable {
    /// Types 6 and 7: before the next blank line.
    case blankLine
    /// Types 1–5: on the line that contains one of these ASCII sequences, compared
    /// case-insensitively.
    case containing([[UInt16]])

    func isEnded(byLineIn units: [UInt16], from start: Int, to end: Int, isBlank: Bool) -> Bool {
        switch self {
        case .blankLine:
            isBlank
        case let .containing(sequences):
            sequences.contains { MarkdownParagraphScanner.contains($0, in: units, from: start, to: end) }
        }
    }
}

extension MarkdownParagraphScanner {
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

    /// CommonMark §4.6 HTML block starts.
    func htmlStart(at index: Int, to end: Int, interruptsParagraph: Bool) -> MarkdownLeafStart? {
        guard let blockEnd = htmlBlockEnd(at: index, to: end, interruptsParagraph: interruptsParagraph) else {
            return nil
        }
        if blockEnd != .blankLine, blockEnd.isEnded(byLineIn: units, from: index, to: end, isBlank: false) {
            return .singleLine
        }
        return .leaf(.html(blockEnd))
    }

    private func htmlBlockEnd(at index: Int, to end: Int, interruptsParagraph: Bool) -> MarkdownHTMLBlockEnd? {
        let next = index + 1
        if Self.contains(Array("!--".utf16), in: units, from: next, to: min(end, next + 3)) {
            return .containing([Array("-->".utf16)])
        }
        if next < end, units[next] == MarkdownUnit.question {
            return .containing([Array("?>".utf16)])
        }
        if Self.contains(Array("![CDATA[".utf16), in: units, from: next, to: min(end, next + 8)) {
            return .containing([Array("]]>".utf16)])
        }
        if next + 1 < end, units[next] == MarkdownUnit.exclamation, MarkdownUnit.isASCIILetter(units[next + 1]) {
            return .containing([[MarkdownUnit.greaterThan]])
        }
        let isClosing = next < end && units[next] == MarkdownUnit.slash
        let nameStart = isClosing ? next + 1 : next
        var nameEnd = nameStart
        guard nameStart < end, MarkdownUnit.isASCIILetter(units[nameStart]) else { return nil }
        while nameEnd < end, MarkdownUnit.isASCIILetter(units[nameEnd]) || MarkdownUnit.isASCIIDigit(units[nameEnd])
            || units[nameEnd] == MarkdownUnit.dash
        {
            nameEnd += 1
        }
        let name = String(decoding: units[nameStart ..< nameEnd].map(MarkdownUnit.lowercased), as: UTF16.self)
        let after: UInt16? = nameEnd < end ? units[nameEnd] : nil
        let endsName = after == nil || MarkdownUnit.isSpaceOrTab(after) || after == MarkdownUnit.greaterThan
        if !isClosing, endsName, Self.rawTextTags.contains(name) {
            return .containing(Self.rawTextClosers)
        }
        let endsSelfClosing = after == MarkdownUnit.slash && nameEnd + 1 < end
            && units[nameEnd + 1] == MarkdownUnit.greaterThan
        if endsName || endsSelfClosing, Self.blockTags.contains(name) {
            return .blankLine
        }
        // Type 7: a complete tag alone on its line, which cannot interrupt a paragraph.
        // micromark reads `</pre>` and `<pre/>` here too.
        guard !interruptsParagraph, isCompleteTagLine(from: index, to: end) else {
            return nil
        }
        return .blankLine
    }

    /// A complete open or closing tag (CommonMark §6.6) from `index`, then only
    /// whitespace to `end`.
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
            guard cursor < end, units[cursor] == MarkdownUnit.greaterThan else { return false }
            return skipSpaces(from: cursor + 1, to: end) == end
        }
        while true {
            let spacesStart = cursor
            cursor = skipSpaces(from: cursor, to: end)
            guard cursor < end else { return false }
            if units[cursor] == MarkdownUnit.greaterThan {
                return skipSpaces(from: cursor + 1, to: end) == end
            }
            if units[cursor] == MarkdownUnit.slash {
                guard cursor + 1 < end, units[cursor + 1] == MarkdownUnit.greaterThan else { return false }
                return skipSpaces(from: cursor + 2, to: end) == end
            }
            guard cursor > spacesStart, let attributeEnd = attributeEnd(at: cursor, to: end) else { return false }
            cursor = attributeEnd
        }
    }

    /// The end of an attribute name and its optional `= value`, or `nil`.
    private func attributeEnd(at start: Int, to end: Int) -> Int? {
        let first = units[start]
        guard MarkdownUnit.isASCIILetter(first) || first == MarkdownUnit.underscore || first == MarkdownUnit.colon
        else {
            return nil
        }
        var cursor = start + 1
        while cursor < end, Self.isAttributeNameUnit(units[cursor]) {
            cursor += 1
        }
        var valueStart = skipSpaces(from: cursor, to: end)
        guard valueStart < end, units[valueStart] == MarkdownUnit.equals else { return cursor }
        valueStart = skipSpaces(from: valueStart + 1, to: end)
        guard valueStart < end else { return nil }
        let quote = units[valueStart]
        if quote == MarkdownUnit.quote || quote == MarkdownUnit.apostrophe {
            var close = valueStart + 1
            while close < end, units[close] != quote {
                close += 1
            }
            return close < end ? close + 1 : nil
        }
        var valueEnd = valueStart
        while valueEnd < end, !MarkdownUnit.isSpaceOrTab(units[valueEnd]), !Self.endsUnquotedValue(units[valueEnd]) {
            valueEnd += 1
        }
        return valueEnd > valueStart ? valueEnd : nil
    }

    private static func isTagNameUnit(_ unit: UInt16) -> Bool {
        MarkdownUnit.isASCIILetter(unit) || MarkdownUnit.isASCIIDigit(unit) || unit == MarkdownUnit.dash
    }

    private static func isAttributeNameUnit(_ unit: UInt16) -> Bool {
        isTagNameUnit(unit) || unit == MarkdownUnit.underscore || unit == MarkdownUnit.dot || unit == MarkdownUnit.colon
    }

    private static func endsUnquotedValue(_ unit: UInt16) -> Bool {
        [MarkdownUnit.quote, MarkdownUnit.apostrophe, MarkdownUnit.equals, MarkdownUnit.lessThan,
         MarkdownUnit.greaterThan, MarkdownUnit.backtick].contains(unit)
    }
}
