import Foundation

/// Tracks MDX JSX tag, `{…}` expression, JS string, and comment balance for line-break scanners.
struct MarkdownMDXBalance: Equatable {
    enum Mode: Equatable { case markup, script }
    private enum PendingDeclaration { case moduleSpecifier, initializer, body }
    private enum SlashContext { case literal, division, ambiguous }

    private static let prefixWords: Set<String> = [
        "return", "throw", "case", "yield", "await", "typeof", "void", "delete", "new",
        "in", "instanceof", "of", "else", "do", "default", "export", "import", "from",
        "const", "let", "var", "extends", "class", "function",
    ]
    private static let operandPunctuators: Set<UInt16> = Set("(,=:[!&|?{~+-*%^>/".utf16)

    let mode: Mode
    private(set) var braceDepth = 0
    private var parenDepth = 0
    private var bracketDepth = 0
    private var interpolations: [Int] = []
    private var isUncertain = false
    private var needsOperand = false
    private var pendingConditionals = 0
    private var pendingDeclaration: PendingDeclaration?
    private(set) var isInTag = false
    private var quote: UInt16?
    private var quoteEndsAtLineEnding = false
    private var isInBlockComment = false
    private var slashContext = SlashContext.literal

    init(mode: Mode) {
        self.mode = mode
    }

    private var atTopLevel: Bool {
        braceDepth == 0 && parenDepth == 0 && bracketDepth == 0
    }

    var isBalanced: Bool {
        !isUncertain && atTopLevel && !isInTag && quote == nil && !isInBlockComment
            && (mode == .markup || (!needsOperand && pendingConditionals == 0 && pendingDeclaration == nil))
    }

    mutating func consumeLine(_ units: [UInt16], from start: Int, to end: Int) {
        var idx = start
        while idx < end {
            idx = step(units, at: idx, end: end)
        }
        if idx == end { endLine() }
    }

    mutating func step(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let unit = units[index]
        if isUncertain { return end }
        if unit == MarkdownUnit.lineFeed || unit == MarkdownUnit.carriageReturn {
            endLine()
            return index + 1
        }
        if let open = quote { return stepInQuote(units, at: index, end: end, open: open) }
        if isInBlockComment { return stepInBlockComment(units, at: index, end: end) }
        if braceDepth > 0 || mode == .script { return stepInCode(units, at: index, end: end) }
        return isInTag ? stepInTag(unit, at: index) : stepInMarkup(unit, at: index)
    }

    private mutating func stepInBlockComment(_ units: [UInt16], at index: Int, end: Int) -> Int {
        if units[index] == MarkdownUnit.asterisk, index + 1 < end, units[index + 1] == MarkdownUnit.slash {
            isInBlockComment = false
            return index + 2
        }
        return index + 1
    }

    private mutating func stepInTag(_ unit: UInt16, at index: Int) -> Int {
        switch unit {
        case MarkdownUnit.quote, MarkdownUnit.apostrophe:
            quote = unit
            quoteEndsAtLineEnding = false
        case MarkdownUnit.openBrace:
            braceDepth += 1
            slashContext = .literal
        case MarkdownUnit.greaterThan:
            isInTag = false
        default: break
        }
        return index + 1
    }

    private mutating func stepInMarkup(_ unit: UInt16, at index: Int) -> Int {
        switch unit {
        case MarkdownUnit.backslash: return index + 2
        case MarkdownUnit.lessThan: isInTag = true
        case MarkdownUnit.openBrace:
            braceDepth += 1
            slashContext = .literal
        default: break
        }
        return index + 1
    }

    private mutating func endLine() {
        if quote != nil, quoteEndsAtLineEnding { quote = nil }
    }

    private mutating func stepInQuote(_ units: [UInt16], at index: Int, end: Int, open: UInt16) -> Int {
        let unit = units[index]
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
            quote = nil; braceDepth += 1; interpolations.append(braceDepth); slashContext = .literal
            return index + 2
        }
        if unit == open { quote = nil }
        return index + 1
    }

    private mutating func stepInCode(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let unit = units[index]
        let next = index + 1 < end ? units[index + 1] : nil
        if MarkdownUnit.isSpaceOrTab(unit) { return index + 1 }
        if MarkdownUnit.isASCIILetter(unit) || unit == MarkdownUnit.underscore || unit == MarkdownUnit.dollar {
            return readWord(units, at: index, end: end)
        }
        if let advanced = stepSpecialCodeToken(units, at: index, end: end, unit: unit, next: next) { return advanced }
        trackDelimiters(unit)
        needsOperand = Self.operandPunctuators.contains(unit) || unit == MarkdownUnit.dot
        slashContext = (unit == MarkdownUnit.closeParen || unit == MarkdownUnit.closeBrace)
            ? .ambiguous : (needsOperand || unit == MarkdownUnit.semicolon ? .literal : .division)
        return index + 1
    }

    private mutating func stepSpecialCodeToken(
        _ units: [UInt16], at index: Int, end: Int, unit: UInt16, next: UInt16?
    ) -> Int? {
        switch unit {
        case MarkdownUnit.quote, MarkdownUnit.apostrophe:
            if atTopLevel, pendingDeclaration == .moduleSpecifier { pendingDeclaration = nil }
            quote = unit
            quoteEndsAtLineEnding = true
            needsOperand = false
            slashContext = .division
            return index + 1
        case MarkdownUnit.backtick:
            quote = unit
            quoteEndsAtLineEnding = false
            needsOperand = false
            slashContext = .division
            return index + 1
        case MarkdownUnit.slash:
            return stepAtSlash(units, at: index, end: end, next: next)
        case MarkdownUnit.lessThan:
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
            return nil
        }
    }

    private mutating func stepAtSlash(_ units: [UInt16], at index: Int, end: Int, next: UInt16?) -> Int {
        if next == MarkdownUnit.asterisk { isInBlockComment = true; return index + 2 }
        if next == MarkdownUnit.slash {
            var lineEnd = index + 2
            while lineEnd < end, units[lineEnd] != MarkdownUnit.lineFeed,
                  units[lineEnd] != MarkdownUnit.carriageReturn
            {
                lineEnd += 1
            }
            return lineEnd
        }
        if slashContext == .division { needsOperand = true; slashContext = .literal; return index + 1 }
        guard slashContext == .literal, let close = Self.literalEnd(units, from: index + 1, end: end) else {
            isUncertain = true; return end
        }
        slashContext = .division; needsOperand = false
        return close
    }

    private mutating func trackDelimiters(_ unit: UInt16) {
        if atTopLevel, pendingDeclaration == .moduleSpecifier,
           unit == MarkdownUnit.openParen || unit == MarkdownUnit.dot
        {
            pendingDeclaration = nil
        }
        if trackBrackets(unit) { return }
        if atTopLevel {
            if unit == MarkdownUnit.equals, pendingDeclaration == .initializer {
                pendingDeclaration = nil
            } else if unit == MarkdownUnit.question {
                pendingConditionals += 1
            } else if unit == MarkdownUnit.colon {
                pendingConditionals = max(0, pendingConditionals - 1)
            }
        }
    }

    private mutating func trackBrackets(_ unit: UInt16) -> Bool {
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
        default: return false
        }
        return true
    }

    /// Reads a full JS identifier including ASCII digits, `_`, and `$` so `class_name` / `const2`
    /// never trigger `class` / `const` pending declarations (BUG-08).
    private mutating func readWord(_ units: [UInt16], at index: Int, end: Int) -> Int {
        var cursor = index + 1
        while cursor < end {
            let unit = units[cursor]
            guard MarkdownUnit.isASCIILetter(unit) || MarkdownUnit.isASCIIDigit(unit)
                || unit == MarkdownUnit.underscore || unit == MarkdownUnit.dollar else { break }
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
}

private extension MarkdownMDXBalance {
    static func literalEnd(_ units: [UInt16], from start: Int, end: Int) -> Int? {
        var idx = start; var inClass = false
        while idx < end {
            switch units[idx] {
            case MarkdownUnit.lineFeed, MarkdownUnit.carriageReturn: return nil
            case MarkdownUnit.backslash:
                let esc = idx + 1 < end ? units[idx + 1] : MarkdownUnit.lineFeed
                if esc == MarkdownUnit.lineFeed || esc == MarkdownUnit.carriageReturn { return nil }
                idx += 1
            case MarkdownUnit.openBracket: inClass = true
            case MarkdownUnit.closeBracket: inClass = false
            case MarkdownUnit.slash where !inClass: return idx + 1
            default: break
            }
            idx += 1
        }
        return nil
    }
}
