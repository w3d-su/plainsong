import Foundation

/// Whether the MDX JSX tags, `{…}` expressions, JavaScript strings and comments opened so
/// far are closed. The line-break scanners use it to keep an MDX flow block (JSX, an
/// expression or ESM) going across blank lines while it is unbalanced, and to find where
/// an inline tag or expression ends. It is a bracket counter, not a JavaScript parser:
/// a construct it cannot follow stays open, which only makes the caller leave more text
/// alone.
struct MarkdownMDXBalance: Equatable {
    enum Mode: Equatable {
        /// Markdown text with JSX tags and `{…}` expressions (a flow element or inline).
        case markup
        /// JavaScript only (ESM `import`/`export`): `<` is an operator, not a tag.
        case script
    }

    let mode: Mode
    private(set) var braceDepth = 0
    private(set) var isInTag = false
    private var quote: UInt16?
    /// JavaScript `'` and `"` strings end at a line ending; JSX attribute strings and
    /// template literals do not.
    private var quoteEndsAtLineEnding = false
    private var isInBlockComment = false

    init(mode: Mode) {
        self.mode = mode
    }

    var isBalanced: Bool {
        braceDepth == 0 && !isInTag && quote == nil && !isInBlockComment
    }

    /// Consumes one line's units, then its line ending.
    mutating func consumeLine(_ units: [UInt16], from start: Int, to end: Int) {
        var index = start
        while index < end {
            index = step(units, at: index, end: end)
        }
        endLine()
    }

    /// Consumes the unit at `index`, with any unit it pairs with, and returns the next
    /// index. A `\n` in `units` ends the line.
    mutating func step(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let unit = units[index]
        if unit == MarkdownUnit.lineFeed {
            endLine()
            return index + 1
        }
        if let open = quote {
            return stepInQuote(units, at: index, end: end, open: open)
        }
        if isInBlockComment {
            if unit == MarkdownUnit.asterisk, index + 1 < end, units[index + 1] == MarkdownUnit.slash {
                isInBlockComment = false
                return index + 2
            }
            return index + 1
        }
        if braceDepth > 0 || mode == .script {
            return stepInCode(units, at: index, end: end)
        }
        if isInTag {
            stepInTag(unit)
            return index + 1
        }
        switch unit {
        case MarkdownUnit.backslash:
            return index + 2
        case MarkdownUnit.lessThan:
            isInTag = true
        case MarkdownUnit.openBrace:
            braceDepth += 1
        default:
            break
        }
        return index + 1
    }

    private mutating func endLine() {
        if quote != nil, quoteEndsAtLineEnding {
            quote = nil
        }
    }

    private mutating func stepInQuote(_ units: [UInt16], at index: Int, end _: Int, open: UInt16) -> Int {
        let unit = units[index]
        // JSX attribute strings have no escapes; JavaScript strings do.
        if unit == MarkdownUnit.backslash, braceDepth > 0 || mode == .script {
            return index + 2
        }
        if unit == open {
            quote = nil
        }
        return index + 1
    }

    private mutating func stepInCode(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let unit = units[index]
        let next = index + 1 < end ? units[index + 1] : nil
        switch unit {
        case MarkdownUnit.quote, MarkdownUnit.apostrophe:
            quote = unit
            quoteEndsAtLineEnding = true
        case MarkdownUnit.backtick:
            quote = unit
            quoteEndsAtLineEnding = false
        case MarkdownUnit.slash where next == MarkdownUnit.asterisk:
            isInBlockComment = true
            return index + 2
        case MarkdownUnit.slash where next == MarkdownUnit.slash:
            var lineEnd = index
            while lineEnd < end, units[lineEnd] != MarkdownUnit.lineFeed {
                lineEnd += 1
            }
            return lineEnd
        case MarkdownUnit.openBrace:
            braceDepth += 1
        case MarkdownUnit.closeBrace:
            braceDepth = max(0, braceDepth - 1)
        default:
            break
        }
        return index + 1
    }

    private mutating func stepInTag(_ unit: UInt16) {
        switch unit {
        case MarkdownUnit.quote, MarkdownUnit.apostrophe:
            quote = unit
            quoteEndsAtLineEnding = false
        case MarkdownUnit.openBrace:
            braceDepth += 1
        case MarkdownUnit.greaterThan:
            isInTag = false
        default:
            break
        }
    }
}
