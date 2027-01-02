import Foundation

/// Tracks MDX JSX tag, `{…}` expression, JS string, and comment balance for line-break scanners.
struct MarkdownMDXBalance: Equatable {
    enum Mode: Equatable { case markup, script }
    /// A blank line after a binding or a parameter list can still be inside ESM.
    private enum PendingDeclaration { case moduleSpecifier, initializer, body }
    private enum SlashContext { case literal, division, ambiguous }

    /// These keywords can precede a regex, but the same spelling can also be a
    /// property name. Leave the expression open if a slash actually follows.
    private static let prefixWords: Set<String> = [
        "return", "throw", "case", "yield", "await", "typeof", "void", "delete", "new",
        "in", "instanceof", "of", "else", "do", "default", "export", "import", "from",
        "const", "let", "var", "extends", "class", "function",
    ]
    /// Punctuators after which JavaScript expects an operand. `<` is left out: in JSX,
    /// `</` closes a tag.
    private static let operandPunctuators: Set<UInt16> = Set("(,=:[!&|?{~+-*%^>/".utf16)

    let mode: Mode
    private(set) var braceDepth = 0, isInTag = false
    private var parenDepth = 0, bracketDepth = 0, interpolations: [Int] = []
    private var isUncertain = false, needsOperand = false, pendingConditionals = 0
    private var pendingDeclaration: PendingDeclaration?, quote: UInt16?
    private var quoteEndsAtLineEnding = false, isInBlockComment = false, slashContext = SlashContext.literal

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

    /// Consumes one line's units, then its line ending.
    mutating func consumeLine(_ units: [UInt16], from start: Int, to end: Int) {
        var idx = start
        while idx < end {
            idx = step(units, at: idx, end: end)
        }
        if idx == end, quoteEndsAtLineEnding { quote = nil }
    }

    /// Consumes the unit at `index`, with any unit it pairs with, and returns the next
    /// index. CR, LF and CRLF all end a line.
    mutating func step(_ units: [UInt16], at index: Int, end: Int) -> Int {
        if isUncertain { return end }
        let unit = units[index]
        if unit == 0x0A || unit == 0x0D {
            if quoteEndsAtLineEnding { quote = nil }
            return index + 1
        }
        if let open = quote { return stepInQuote(units, at: index, end: end, open: open) }
        if isInBlockComment {
            if unit == 0x2A, index + 1 < end, units[index + 1] == 0x2F {
                isInBlockComment = false
                return index + 2
            }
            return index + 1
        }
        if braceDepth > 0 || mode == .script { return stepInCode(units, at: index, end: end) }
        return stepMarkup(unit: unit, at: index)
    }

    private mutating func stepMarkup(unit: UInt16, at index: Int) -> Int {
        switch (isInTag, unit) {
        case (true, 0x22), (true, 0x27):
            quote = unit
            quoteEndsAtLineEnding = false
        case (true, 0x3E): isInTag = false
        case (false, 0x5C): return index + 2
        case (false, 0x3C): isInTag = true
        case (_, 0x7B):
            braceDepth += 1
            slashContext = .literal
        default: break
        }
        return index + 1
    }

    private mutating func stepInQuote(_ units: [UInt16], at index: Int, end: Int, open: UInt16) -> Int {
        let unit = units[index]
        if unit == 0x5C, braceDepth > 0 || mode == .script {
            return index + (index + 2 < end && units[index + 1] == 0x0D && units[index + 2] == 0x0A ? 3 : 2)
        }
        if open == 0x60, unit == 0x24, index + 1 < end, units[index + 1] == 0x7B {
            quote = nil
            braceDepth += 1
            interpolations.append(braceDepth)
            slashContext = .literal
            return index + 2
        }
        if unit == open { quote = nil }
        return index + 1
    }

    private mutating func stepInCode(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let unit = units[index]
        if unit.isSpaceOrTab { return index + 1 }
        if unit.isASCIILetter || unit == 0x5F || unit == 0x24 { return readWord(units, at: index, end: end) }
        let next = index + 1 < end ? units[index + 1] : nil
        if let advanced = stepSpecialToken(units, at: index, end: end, unit: unit, next: next) { return advanced }
        trackDelimiter(unit)
        needsOperand = Self.operandPunctuators.contains(unit) || unit == 0x2E
        slashContext = (unit == 0x29 || unit == 0x7D)
            ? .ambiguous : (needsOperand || unit == 0x3B ? .literal : .division)
        return index + 1
    }

    private mutating func stepSpecialToken(
        _ units: [UInt16], at index: Int, end: Int, unit: UInt16, next: UInt16?
    ) -> Int? {
        switch unit {
        case 0x22, 0x27, 0x60:
            if unit != 0x60, atTopLevel, pendingDeclaration == .moduleSpecifier { pendingDeclaration = nil }
            quote = unit
            quoteEndsAtLineEnding = unit != 0x60
            needsOperand = false
            slashContext = .division
            return index + 1
        case 0x2F: return stepAtSlash(units, at: index, end: end, next: next)
        case 0x3C:
            // After an operand this is a comparison or shift. Where an operand
            // may start, JSX has its own quoting and expression rules.
            guard slashContext == .division else {
                isUncertain = true
                return end
            }
            needsOperand = true
            slashContext = .literal
            return index + (next == unit ? 2 : 1)
        case 0x2B where next == unit, 0x2D where next == unit:
            slashContext = .ambiguous
            return index + 2
        case 0x3F where next == 0x3F || next == 0x2E:
            needsOperand = true
            slashContext = .literal
            return index + 2
        default: return nil
        }
    }

    private mutating func stepAtSlash(_ units: [UInt16], at index: Int, end: Int, next: UInt16?) -> Int {
        if next == 0x2A {
            isInBlockComment = true
            return index + 2
        }
        if next == 0x2F { return units[(index + 2) ..< end].firstIndex { $0 == 0x0A || $0 == 0x0D } ?? end }
        if slashContext == .division {
            needsOperand = true
            slashContext = .literal
            return index + 1
        }
        guard slashContext == .literal, let close = Self.regexLiteralEnd(units, from: index + 1, end: end) else {
            isUncertain = true
            return end
        }
        slashContext = .division
        needsOperand = false
        return close
    }

    private mutating func trackDelimiter(_ unit: UInt16) {
        switch unit {
        case 0x7B:
            if atTopLevel, pendingDeclaration == .body { pendingDeclaration = nil }
            braceDepth += 1
        case 0x7D:
            if interpolations
                .last == braceDepth
            {
                interpolations.removeLast()
                quote = 0x60
                quoteEndsAtLineEnding = false
            }
            braceDepth = max(0, braceDepth - 1)
        case 0x28:
            if atTopLevel, pendingDeclaration == .moduleSpecifier { pendingDeclaration = nil }
            parenDepth += 1
        case 0x29: parenDepth = max(0, parenDepth - 1)
        case 0x5B: bracketDepth += 1
        case 0x5D: bracketDepth = max(0, bracketDepth - 1)
        default: trackTopLevelToken(unit)
        }
    }

    private mutating func trackTopLevelToken(_ unit: UInt16) {
        guard atTopLevel else { return }
        switch unit {
        case 0x2E where pendingDeclaration == .moduleSpecifier: pendingDeclaration = nil
        case 0x3D where pendingDeclaration == .initializer: pendingDeclaration = nil
        case 0x3F: pendingConditionals += 1
        case 0x3A: pendingConditionals = max(0, pendingConditionals - 1)
        default: break
        }
    }

    /// Reads a full JS identifier including ASCII digits, `_`, and `$` (BUG-08).
    private mutating func readWord(_ units: [UInt16], at index: Int, end: Int) -> Int {
        let cur: Int = units[(index + 1) ..< end].firstIndex {
            !($0.isASCIILetter || $0.isASCIIDigit || $0 == 0x5F || $0 == 0x24)
        } ?? end
        let word = String(decoding: units[index ..< cur], as: UTF16.self)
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
        return cur
    }

    private static func regexLiteralEnd(_ units: [UInt16], from start: Int, end: Int) -> Int? {
        var idx = start, inClass = false
        while idx < end {
            switch units[idx] {
            case 0x0A, 0x0D: return nil
            case 0x5C:
                guard idx + 1 < end, units[idx + 1] != 0x0A, units[idx + 1] != 0x0D else { return nil }
                idx += 1
            case 0x5B: inClass = true
            case 0x5D: inClass = false
            case 0x2F where !inClass: return idx + 1
            default: break
            }
            idx += 1
        }
        return nil
    }
}
