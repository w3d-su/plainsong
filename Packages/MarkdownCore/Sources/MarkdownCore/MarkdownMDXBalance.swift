import Foundation

/// Whether the MDX JSX tags, `{…}` expressions, JavaScript strings and comments opened so
/// far are closed. The line-break scanners use it to keep an MDX flow block (JSX, an
/// expression or ESM) going across blank lines while it is unbalanced, and to find where
/// an inline tag or expression ends. It is a bracket counter, not a JavaScript parser:
/// a construct it cannot follow stays open, which only makes the caller leave more text
/// alone. Ambiguous slashes and JSX inside JavaScript keep the construct open.
struct MarkdownMDXBalance: Equatable {
    enum Mode: Equatable {
        /// Markdown text with JSX tags and `{…}` expressions (a flow element or inline).
        case markup
        /// JavaScript only (ESM `import`/`export`).
        case script
    }

    let mode: Mode
    private(set) var braceDepth = 0
    private var parenDepth = 0
    private var bracketDepth = 0
    /// Brace depth at each open template interpolation, innermost last.
    private var interpolations: [Int] = []
    private var isUncertain = false
    private var needsOperand = false
    private var pendingConditionals = 0
    /// A blank line after a binding or a parameter list can still be inside ESM.
    private enum PendingDeclaration {
        case moduleSpecifier, initializer, body
    }

    private var pendingDeclaration: PendingDeclaration?
    private(set) var isInTag = false
    private var quote: UInt16?
    /// JavaScript `'` and `"` strings end at a line ending; JSX attribute strings and
    /// template literals do not.
    private var quoteEndsAtLineEnding = false
    private var isInBlockComment = false
    private enum SlashContext {
        case literal, division, ambiguous
    }

    private var slashContext = SlashContext.literal

    init(mode: Mode) {
        self.mode = mode
    }

    private var atTopLevel: Bool {
        braceDepth == 0 && parenDepth == 0 && bracketDepth == 0
    }

    var isBalanced: Bool {
        !isUncertain && atTopLevel
            && !isInTag && quote == nil && !isInBlockComment
            && (mode == .markup || (!needsOperand && pendingConditionals == 0 && pendingDeclaration == nil))
    }

    /// Consumes one line's units, then its line ending.
    mutating func consumeLine(_ units: [UInt16], from start: Int, to end: Int) {
        var index = start
        while index < end {
            index = step(units, at: index, end: end)
        }
        // A final unescaped backslash in a JS string consumed the line ending.
        if index == end { endLine() }
    }

    /// Consumes the unit at `index`, with any unit it pairs with, and returns the next
    /// index. CR, LF and CRLF all end a line.
    mutating func step(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let unit = units[index]
        if isUncertain { return end }
        if unit == MarkdownUnit.lineFeed || unit == MarkdownUnit.carriageReturn {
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
            slashContext = .literal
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

    private mutating func stepInQuote(_ units: [UInt16], at index: Int, end: Int, open: UInt16) -> Int {
        let unit = units[index]
        // JSX attribute strings have no escapes; JavaScript strings do.
        if unit == MarkdownUnit.backslash, braceDepth > 0 || mode == .script {
            if index + 2 < end, units[index + 1] == MarkdownUnit.carriageReturn,
               units[index + 2] == MarkdownUnit.lineFeed
            {
                return index + 3
            }
            return index + 2
        }
        if open == MarkdownUnit.backtick, unit == MarkdownUnit.dollar,
           index + 1 < end, units[index + 1] == MarkdownUnit.openBrace
        {
            quote = nil
            braceDepth += 1
            interpolations.append(braceDepth)
            slashContext = .literal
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
        if MarkdownUnit.isSpaceOrTab(unit) { return index + 1 }
        if MarkdownUnit.isASCIILetter(unit) {
            return readWord(units, at: index, end: end)
        }
        switch unit {
        case MarkdownUnit.quote, MarkdownUnit.apostrophe:
            if atTopLevel, pendingDeclaration == .moduleSpecifier {
                pendingDeclaration = nil
            }
            quote = unit
            quoteEndsAtLineEnding = true
        case MarkdownUnit.backtick:
            quote = unit
            quoteEndsAtLineEnding = false
        case MarkdownUnit.slash:
            return stepAtSlash(units, at: index, end: end, next: next)
        case MarkdownUnit.lessThan:
            // After an operand this is a comparison or shift. Where an operand
            // may start, JSX has its own quoting and expression rules.
            guard slashContext == .division else {
                isUncertain = true
                return end
            }
            needsOperand = true
            slashContext = .literal
            return index + (next == unit ? 2 : 1)
        case MarkdownUnit.plus where next == unit, MarkdownUnit.dash where next == unit:
            slashContext = .ambiguous
            return index + 2
        case MarkdownUnit.question where next == MarkdownUnit.question || next == MarkdownUnit.dot:
            needsOperand = true
            slashContext = .literal
            return index + 2
        default:
            trackDelimiters(unit)
        }
        needsOperand = Self.operandPunctuators.contains(unit) || unit == MarkdownUnit.dot
        slashContext = needsOperand || unit == MarkdownUnit.semicolon ? .literal : .division
        if unit == MarkdownUnit.closeParen || unit == MarkdownUnit.closeBrace {
            slashContext = .ambiguous
        }
        return index + 1
    }

    private mutating func stepAtSlash(_ units: [UInt16], at index: Int, end: Int, next: UInt16?) -> Int {
        if next == MarkdownUnit.asterisk {
            isInBlockComment = true
            return index + 2
        }
        if next == MarkdownUnit.slash {
            var lineEnd = index + 2
            while lineEnd < end, units[lineEnd] != MarkdownUnit.lineFeed,
                  units[lineEnd] != MarkdownUnit.carriageReturn
            {
                lineEnd += 1
            }
            return lineEnd
        }
        if slashContext == .division {
            needsOperand = true
            slashContext = .literal
            return index + 1
        }
        guard slashContext == .literal, let close = Self.literalEnd(units, from: index + 1, end: end) else {
            isUncertain = true
            return end
        }
        slashContext = .division
        needsOperand = false
        return close
    }

    private mutating func trackDelimiters(_ unit: UInt16) {
        // import(...) and import.meta are expressions. Only a static import
        // requires a quoted module specifier at the top level.
        if atTopLevel, pendingDeclaration == .moduleSpecifier,
           unit == MarkdownUnit.openParen || unit == MarkdownUnit.dot
        {
            pendingDeclaration = nil
        }
        switch unit {
        case MarkdownUnit.openBrace:
            if atTopLevel, pendingDeclaration == .body { pendingDeclaration = nil }
            braceDepth += 1
        case MarkdownUnit.closeBrace:
            if interpolations.last == braceDepth {
                interpolations.removeLast()
                quote = MarkdownUnit.backtick
                quoteEndsAtLineEnding = false
            }
            braceDepth = max(0, braceDepth - 1)
        case MarkdownUnit.openParen: parenDepth += 1
        case MarkdownUnit.closeParen: parenDepth = max(0, parenDepth - 1)
        case MarkdownUnit.openBracket: bracketDepth += 1
        case MarkdownUnit.closeBracket: bracketDepth = max(0, bracketDepth - 1)
        case MarkdownUnit.equals where atTopLevel && pendingDeclaration == .initializer: pendingDeclaration = nil
        case MarkdownUnit.question where atTopLevel: pendingConditionals += 1
        case MarkdownUnit.colon where atTopLevel: pendingConditionals = max(0, pendingConditionals - 1)
        default: break
        }
    }

    /// These keywords can precede a regex, but the same spelling can also be a
    /// property name. Leave the expression open if a slash actually follows.
    private static let prefixWords: Set<String> = [
        "return", "throw", "case", "yield", "await", "typeof", "void", "delete", "new",
        "in", "instanceof", "of", "else", "do", "default", "export", "import", "from",
        "const", "let", "var", "extends", "class", "function",
    ]

    private mutating func readWord(_ units: [UInt16], at index: Int, end: Int) -> Int {
        var cursor = index + 1
        while cursor < end, MarkdownUnit.isASCIILetter(units[cursor]) {
            cursor += 1
        }
        let word = String(decoding: units[index ..< cursor], as: UTF16.self)
        if mode == .script, atTopLevel {
            switch word {
            case "import": pendingDeclaration = .moduleSpecifier
            case "const": pendingDeclaration = .initializer
            case "class", "function": pendingDeclaration = .body
            default: break
            }
        }
        needsOperand = Self.prefixWords.contains(word)
        slashContext = needsOperand ? .ambiguous : .division
        return cursor
    }

    /// Where a regular expression literal whose body starts at `start` ends: after the
    /// first `/` outside a `[…]` class and not escaped. Not closed when its line ends
    /// first.
    private static func literalEnd(_ units: [UInt16], from start: Int, end: Int) -> Int? {
        var index = start
        var isInClass = false
        while index < end {
            switch units[index] {
            case MarkdownUnit.lineFeed, MarkdownUnit.carriageReturn:
                return nil
            case MarkdownUnit.backslash:
                let escaped = index + 1 < end ? units[index + 1] : MarkdownUnit.lineFeed
                if escaped == MarkdownUnit.lineFeed || escaped == MarkdownUnit.carriageReturn {
                    return nil
                }
                index += 1
            case MarkdownUnit.openBracket:
                isInClass = true
            case MarkdownUnit.closeBracket:
                isInClass = false
            case MarkdownUnit.slash where !isInClass:
                return index + 1
            default:
                break
            }
            index += 1
        }
        return nil
    }

    /// Punctuators after which JavaScript expects an operand. `<` is left out: in JSX,
    /// `</` closes a tag.
    private static let operandPunctuators: Set<UInt16> = Set("(,=:[!&|?{~+-*%^>/".utf16)

    private mutating func stepInTag(_ unit: UInt16) {
        switch unit {
        case MarkdownUnit.quote, MarkdownUnit.apostrophe:
            quote = unit
            quoteEndsAtLineEnding = false
        case MarkdownUnit.openBrace:
            braceDepth += 1
            slashContext = .literal
        case MarkdownUnit.greaterThan:
            isInTag = false
        default:
            break
        }
    }
}
