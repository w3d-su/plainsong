import Foundation

extension MarkdownParagraphScanner {
    /// MDX JSX tags and `{…}` expressions with only whitespace between and after them
    /// start a flow block, which may interrupt a paragraph; followed by other text they
    /// are paragraph text. A tag or expression still open at the end of its line is
    /// followed to where it closes only outside containers, where no container prefix
    /// can sit inside it; elsewhere it is an unsure block.
    mutating func mdxFlowStart(at index: Int, lineEnd: Int) -> MarkdownLeafStart? {
        // A rejected multiline probe can contain another apparent opener on every
        // line (e.g. inside a JS comment). Limit overlapping probes to their own
        // line and use the same unsure-block fallback as inside containers.
        let canLookAhead = followsMDXAcrossLines && !isInContainer && index >= mdxLookaheadEnd
        let limit = canLookAhead ? units.count : lineEnd
        var balance = MarkdownMDXBalance(mode: .markup)
        var cursor = index
        while true {
            guard startsMDXConstruct(at: cursor, limit: limit) else {
                if cursor > lineEnd {
                    mdxLookaheadEnd = cursor
                }
                return nil
            }
            repeat {
                cursor = balance.step(units, at: cursor, end: limit)
            } while cursor < limit && !balance.isBalanced
            guard balance.isBalanced else {
                break
            }
            cursor = skipSpaces(from: cursor, to: limit)
            let endsLine = cursor == limit || units[cursor] == MarkdownUnit.lineFeed
                || units[cursor] == MarkdownUnit.carriageReturn
            if endsLine {
                var firstLine = MarkdownMDXBalance(mode: .markup)
                firstLine.consumeLine(units, from: index, to: lineEnd)
                return .leaf(.mdx(firstLine))
            }
        }
        var firstLine = MarkdownMDXBalance(mode: .markup)
        firstLine.consumeLine(units, from: index, to: lineEnd)
        return .unsureLeaf(.mdx(firstLine))
    }

    /// `{`, or `<` before a name, `/` or `>`: a `<` before anything else is text.
    private func startsMDXConstruct(at index: Int, limit: Int) -> Bool {
        guard index < limit else { return false }
        if units[index] == MarkdownUnit.openBrace {
            return true
        }
        guard units[index] == MarkdownUnit.lessThan, index + 1 < limit else { return false }
        let next = units[index + 1]
        return MarkdownUnit.isASCIILetter(next) || next == MarkdownUnit.slash || next == MarkdownUnit.greaterThan
            || next == MarkdownUnit.underscore || next == MarkdownUnit.dollar || next >= 0x80
    }

    /// `import` or `export` and a space, as micromark-extension-mdxjs-esm requires.
    func isESMStart(at index: Int, to end: Int) -> Bool {
        Self.esmKeywords.contains { keyword in
            let after = index + keyword.count
            return after < end && units[after] == MarkdownUnit.space && units[index ..< after].elementsEqual(keyword)
        }
    }

    private static let esmKeywords = ["import", "export"].map { Array($0.utf16) }
}
