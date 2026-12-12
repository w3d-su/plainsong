import Foundation

/// Where an open tag and an inline link's destination and title end, for
/// `MarkdownInlineScan`. Both may hold line endings, and a quoted part may hold the
/// unit that would otherwise end them.
extension MarkdownInlineScan {
    /// A failed tag may still be a URI or email autolink. Only those can consume a
    /// `>` after non-tag content, and neither can cross whitespace or another `<`.
    mutating func tagOrAutolinkEnd(from start: Int) -> Int? {
        if MarkdownUnit.isASCIILetter(text[start]), let end = openTagEnd(nameStart: start) {
            return end
        }
        if text[start] == MarkdownUnit.slash, start + 1 < text.count, MarkdownUnit.isASCIILetter(text[start + 1]) {
            var cursor = start + 2
            while cursor < text.count, MarkdownParagraphScanner.isTagNameUnit(text[cursor]) {
                cursor += 1
            }
            cursor = skipWhitespace(from: cursor)
            if cursor < text.count, text[cursor] == MarkdownUnit.greaterThan { return cursor + 1 }
        }
        var cursor = start
        while cursor < text.count, text[cursor] > MarkdownUnit.space, text[cursor] != 0x7F,
              text[cursor] != MarkdownUnit.lessThan
        {
            if text[cursor] == MarkdownUnit.greaterThan {
                let value = String(decoding: text[start ..< cursor], as: UTF16.self)
                return Self.isAutolink(value) ? cursor + 1 : nil
            }
            cursor += 1
        }
        return nil
    }

    private static func isAutolink(_ value: String) -> Bool {
        if value.prefixMatch(of: /[a-zA-Z][a-zA-Z0-9+.\-]{1,31}:/) != nil { return true }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].wholeMatch(of: #/[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~\-]+/#) != nil else { return false }
        return parts[1].split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            label.wholeMatch(of: /[a-zA-Z0-9](?:[a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?/) != nil
        }
    }

    /// The open tag (CommonMark §6.6) whose name starts at `nameStart`: the index after
    /// its `>`, or `nil` when it is not one.
    private mutating func openTagEnd(nameStart: Int) -> Int? {
        var cursor = nameStart
        while cursor < text.count, MarkdownParagraphScanner.isTagNameUnit(text[cursor]) {
            cursor += 1
        }
        while true {
            let spacesStart = cursor
            cursor = skipWhitespace(from: cursor)
            guard cursor < text.count else { return nil }
            if text[cursor] == MarkdownUnit.greaterThan {
                return cursor + 1
            }
            if text[cursor] == MarkdownUnit.slash {
                let close = cursor + 1
                return close < text.count && text[close] == MarkdownUnit.greaterThan ? close + 1 : nil
            }
            guard cursor > spacesStart, let attributeEnd = attributeEnd(at: cursor) else { return nil }
            cursor = attributeEnd
        }
    }

    /// The end of an attribute name and its optional `= value`, or `nil`.
    private mutating func attributeEnd(at start: Int) -> Int? {
        let first = text[start]
        guard MarkdownUnit.isASCIILetter(first) || first == MarkdownUnit.underscore || first == MarkdownUnit.colon
        else {
            return nil
        }
        var cursor = start + 1
        while cursor < text.count, MarkdownParagraphScanner.isAttributeNameUnit(text[cursor]) {
            cursor += 1
        }
        var valueStart = skipWhitespace(from: cursor)
        guard valueStart < text.count, text[valueStart] == MarkdownUnit.equals else { return cursor }
        valueStart = skipWhitespace(from: valueStart + 1)
        guard valueStart < text.count else { return nil }
        let quote = text[valueStart]
        if quote == MarkdownUnit.quote || quote == MarkdownUnit.apostrophe {
            return firstOccurrence(of: [quote], from: valueStart + 1).map { $0 + 1 }
        }
        var valueEnd = valueStart
        while valueEnd < text.count, !Self.isWhitespace(text[valueEnd]),
              !MarkdownParagraphScanner.endsUnquotedValue(text[valueEnd])
        {
            valueEnd += 1
        }
        return valueEnd > valueStart ? valueEnd : nil
    }

    /// An inline link's destination and title (CommonMark §6.3) after the `(` at
    /// `paren`: the index of the `)` that ends them, or `nil` when they are not.
    mutating func resourceEnd(after paren: Int) -> Int? {
        var cursor = skipWhitespace(from: paren + 1)
        guard cursor < text.count else { return nil }
        if text[cursor] == MarkdownUnit.closeParen {
            return cursor
        }
        guard let destinationEnd = destinationEnd(from: cursor) else { return nil }
        cursor = destinationEnd
        if cursor < text.count, text[cursor] == MarkdownUnit.closeParen {
            return cursor
        }
        let titleStart = skipWhitespace(from: cursor)
        guard titleStart > cursor, titleStart < text.count else { return nil }
        cursor = titleStart
        let opener = text[cursor]
        if opener == MarkdownUnit.quote || opener == MarkdownUnit.apostrophe || opener == MarkdownUnit.openParen {
            let closer = opener == MarkdownUnit.openParen ? MarkdownUnit.closeParen : opener
            guard let close = titleCloser(closer, from: cursor + 1) else { return nil }
            cursor = skipWhitespace(from: close + 1)
        }
        return cursor < text.count && text[cursor] == MarkdownUnit.closeParen ? cursor : nil
    }

    /// The end of a link destination from `start`: `<…>` on one line, or a run without
    /// spaces or control characters whose parentheses balance, nested at most 32 deep
    /// as in micromark.
    private func destinationEnd(from start: Int) -> Int? {
        if text[start] == MarkdownUnit.lessThan {
            return enclosedDestinationEnd(from: start + 1)
        }
        var cursor = start
        var depth = 0
        while cursor < text.count, text[cursor] > MarkdownUnit.space, text[cursor] != 0x7F {
            let unit = text[cursor]
            if unit == MarkdownUnit.backslash, cursor + 1 < text.count,
               MarkdownUnit.isASCIIPunctuation(text[cursor + 1])
            {
                cursor += 1
            } else if unit == MarkdownUnit.openParen {
                depth += 1
                if depth > 32 { return nil }
            } else if unit == MarkdownUnit.closeParen {
                if depth == 0 { break }
                depth -= 1
            }
            cursor += 1
        }
        return depth == 0 && cursor > start ? cursor : nil
    }

    /// The end of a `<…>` destination whose text starts at `start`, after its `>`.
    private func enclosedDestinationEnd(from start: Int) -> Int? {
        var cursor = start
        while cursor < text.count {
            switch text[cursor] {
            case MarkdownUnit.greaterThan:
                return cursor + 1
            case MarkdownUnit.lessThan, MarkdownUnit.lineFeed:
                return nil
            case MarkdownUnit.backslash:
                // An escaped unit, unless the line ends.
                if cursor + 1 < text.count, text[cursor + 1] != MarkdownUnit.lineFeed {
                    cursor += 1
                }
            default:
                break
            }
            cursor += 1
        }
        return nil
    }

    /// The first `closer` from `start` that no backslash escapes. A title starts after a
    /// space, so no search starts inside a run of backslashes, and a later search that
    /// starts before the closer an earlier one found finds that closer too.
    private mutating func titleCloser(_ closer: UInt16, from start: Int) -> Int? {
        if let last = titleClosers[closer], last.from <= start, start <= last.at ?? text.count {
            return last.at
        }
        var cursor = start
        while cursor < text.count, text[cursor] != closer {
            cursor += text[cursor] == MarkdownUnit.backslash ? 2 : 1
        }
        let found = cursor < text.count ? cursor : nil
        titleClosers[closer] = (start, found)
        return found
    }

    private func skipWhitespace(from start: Int) -> Int {
        var cursor = start
        while cursor < text.count, Self.isWhitespace(text[cursor]) {
            cursor += 1
        }
        return cursor
    }

    /// A space, a tab or the line feed that joins the paragraph's lines.
    private static func isWhitespace(_ unit: UInt16) -> Bool {
        MarkdownUnit.isSpaceOrTab(unit) || unit == MarkdownUnit.lineFeed
    }
}
