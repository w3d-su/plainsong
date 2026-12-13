import Foundation

/// Which line endings of one paragraph sit inside inline syntax, for the line-break
/// conversions. Line `k`'s ending is index `k`; the last line has none.
///
/// The scan runs over the paragraph's text with container prefixes and indentation
/// removed, left to right as CommonMark does, and marks a line ending protected when it
/// lies inside a code span, inline math (`$…$`, `$$…$$`), raw HTML or an autolink
/// (Markdown), a JSX tag or `{…}` expression (MDX), a `[…]` pair, or a link's `(…)`
/// destination and title. A construct it cannot close in MDX protects the rest of the
/// paragraph: MDX rejects such a file, so nothing there is converted.
struct MarkdownInlineLineEndings {
    /// Inside a code span, math, HTML, JSX, an expression, a bracket pair or a link
    /// destination.
    let isProtected: [Bool]
    /// Inside emphasis, strong emphasis, strikethrough or (MDX) a JSX element, paired
    /// across the line ending: a span that must stay in one paragraph. Computed only
    /// when asked for; all `false` otherwise.
    let isInsideSpan: [Bool]

    init(paragraph: MarkdownParagraph, units: [UInt16], fileKind: FileKind, findsSpans: Bool) {
        var text: [UInt16] = []
        var breaks: [Int] = []
        for (index, line) in paragraph.lines.enumerated() {
            text.append(contentsOf: units[line.contentStart ..< line.end])
            if index < paragraph.lines.count - 1 {
                breaks.append(text.count)
                text.append(MarkdownUnit.lineFeed)
            }
        }
        var scan = MarkdownInlineScan(text: text, breaks: breaks, fileKind: fileKind)
        scan.run()
        isProtected = scan.isProtected

        var inside = Array(repeating: false, count: breaks.count)
        if findsSpans {
            if let spans = MarkdownEmphasisMatcher.matchedSpans(
                runs: scan.runs,
                inlineLinkTexts: scan.inlineLinkTexts,
                bracketPairs: scan.bracketPairs
            ) {
                for span in spans + scan.elementSpans {
                    for index in MarkdownInlineScan.breakIndices(
                        in: breaks,
                        after: span.lowerBound,
                        before: span.upperBound
                    ) {
                        inside[index] = true
                    }
                }
            } else {
                inside = Array(repeating: true, count: breaks.count)
            }
        }
        isInsideSpan = inside
    }
}

/// The left-to-right pass behind `MarkdownInlineLineEndings`. Each construct it skips
/// resumes the scan past its end, and each failed search for a closer is remembered,
/// so the pass stays linear in the paragraph's length.
struct MarkdownInlineScan {
    let text: [UInt16]
    let breaks: [Int]
    let fileKind: FileKind
    private(set) var isProtected: [Bool]
    private(set) var runs: [MarkdownDelimiterRun] = []
    /// Closed `[…]` pairs in the order they close, so inner pairs come first.
    private(set) var bracketPairs: [Range<Int>] = []
    /// The subset followed by a valid inline destination and optional title.
    private(set) var inlineLinkTexts: [Range<Int>] = []
    /// An inline link deactivates every earlier link opener still on the stack.
    /// Image openers can contain links and do not deactivate enclosing links.
    private var lastLinkEnd = 0
    private struct Bracket {
        let offset: Int
        let isImage: Bool
    }

    /// MDX JSX elements, from the end of the opening tag to the start of the closing
    /// one; an element left open runs to the end of the text, as MDX rejects it.
    private(set) var elementSpans: [Range<Int>] = []
    private var openElements: [Int] = []
    /// Per backtick or dollar run length: the offset from which no closing run exists.
    private var unclosedRuns: [UInt16: [Int: Int]] = [:]
    /// Per HTML terminator: the offset from which it does not occur.
    private var missingTerminators: [[UInt16]: Int] = [:]
    /// Per link title closer: the last search, from where it started to the closer it
    /// found (`nil`: none follows).
    var titleClosers: [UInt16: (from: Int, at: Int?)] = [:]

    init(text: [UInt16], breaks: [Int], fileKind: FileKind) {
        self.text = text
        self.breaks = breaks
        self.fileKind = fileKind
        isProtected = Array(repeating: false, count: breaks.count)
    }

    mutating func run() {
        var index = 0
        var openBrackets: [Bracket] = []
        while index < text.count {
            switch text[index] {
            case MarkdownUnit.backslash:
                let escapes = index + 1 < text.count && MarkdownUnit.isASCIIPunctuation(text[index + 1])
                index += escapes ? 2 : 1
            case MarkdownUnit.backtick, MarkdownUnit.dollar:
                index = skipCodeOrMath(at: index)
            case MarkdownUnit.lessThan:
                guard let next = fileKind == .mdx ? skipMDX(at: index) : skipHTML(at: index) else {
                    protect(after: index, before: text.count)
                    return
                }
                index = next
            case MarkdownUnit.openBrace where fileKind == .mdx:
                guard let next = skipMDX(at: index) else {
                    protect(after: index, before: text.count)
                    return
                }
                index = next
            case MarkdownUnit.exclamation where index + 1 < text.count && text[index + 1] == MarkdownUnit.openBracket:
                openBrackets.append(Bracket(offset: index + 1, isImage: true))
                index += 2
            case MarkdownUnit.openBracket:
                openBrackets.append(Bracket(offset: index, isImage: false))
                index += 1
            case MarkdownUnit.closeBracket:
                index = closeBracket(at: index, opener: openBrackets.popLast())
            case MarkdownUnit.asterisk, MarkdownUnit.underscore, MarkdownUnit.tilde:
                index = recordDelimiterRun(at: index)
            default:
                index += 1
            }
        }
        for opened in openElements {
            elementSpans.append(opened ..< text.count)
        }
    }

    // MARK: - Constructs

    /// A code span or remark-math inline math: a run of `` ` `` or `$` closed by the
    /// next run of the same length (CommonMark §6.1); an unclosed run is literal.
    private mutating func skipCodeOrMath(at index: Int) -> Int {
        let marker = text[index]
        let openerEnd = runEnd(from: index)
        let length = openerEnd - index
        if let unclosedFrom = unclosedRuns[marker]?[length], openerEnd >= unclosedFrom {
            return openerEnd
        }
        var cursor = openerEnd
        while cursor < text.count {
            guard text[cursor] == marker else {
                cursor += 1
                continue
            }
            let closerEnd = runEnd(from: cursor)
            if closerEnd - cursor == length {
                protect(after: index, before: closerEnd)
                return closerEnd
            }
            cursor = closerEnd
        }
        unclosedRuns[marker, default: [:]][length] = openerEnd
        return openerEnd
    }

    /// Raw HTML or an autolink (CommonMark §6.5–6.6): from `<` to its terminator. A `<`
    /// that starts no tag, or whose terminator never comes, is literal. An open tag ends
    /// after its quoted attribute values, which may hold `>` and line endings.
    private mutating func skipHTML(at index: Int) -> Int {
        let next = index + 1
        guard next < text.count else { return next }
        if let end = tagOrAutolinkEnd(from: next) {
            protect(after: index, before: end)
            return end
        }
        let terminator: [UInt16]
        let searchStart: Int
        if hasPrefix("!--", at: next) {
            if hasPrefix(">", at: index + 4) { return index + 5 }
            if hasPrefix("->", at: index + 4) { return index + 6 }
            (terminator, searchStart) = (Array("-->".utf16), index + 4)
        } else if text[next] == MarkdownUnit.question {
            (terminator, searchStart) = (Array("?>".utf16), index + 2)
        } else if hasPrefix("![CDATA[", at: next) {
            (terminator, searchStart) = (Array("]]>".utf16), index + 9)
        } else if text[next] == MarkdownUnit.exclamation, startsTagName(at: next + 1) {
            (terminator, searchStart) = ([MarkdownUnit.greaterThan], next)
        } else {
            return next
        }
        guard let found = firstOccurrence(of: terminator, from: searchStart) else { return next }
        let end = found + terminator.count
        protect(after: index, before: end)
        return end
    }

    /// A JSX tag or `{…}` expression, through the unit that balances it; `nil` when
    /// nothing does. A `<` before whitespace is the less-than sign.
    private mutating func skipMDX(at index: Int) -> Int? {
        if text[index] == MarkdownUnit.lessThan {
            let next = index + 1 < text.count ? text[index + 1] : MarkdownUnit.lineFeed
            if MarkdownUnit.isSpaceOrTab(next) || next == MarkdownUnit.lineFeed {
                return index + 1
            }
        }
        var balance = MarkdownMDXBalance(mode: .markup)
        var cursor = index
        repeat {
            cursor = balance.step(text, at: cursor, end: text.count)
        } while cursor < text.count && !balance.isBalanced
        guard balance.isBalanced else {
            return nil
        }
        protect(after: index, before: cursor)
        if text[index] == MarkdownUnit.lessThan {
            recordElementTag(from: index, to: cursor)
        }
        return cursor
    }

    /// Pairs an opening tag with its closing tag; the element's span runs from the
    /// start of one to the end of the other, so a line ending next to a tag is inside.
    private mutating func recordElementTag(from start: Int, to end: Int) {
        if text[start + 1] == MarkdownUnit.slash {
            if let opened = openElements.popLast() {
                elementSpans.append(opened ..< end)
            }
        } else if end - start < 2 || text[end - 2] != MarkdownUnit.slash {
            openElements.append(start)
        }
    }

    /// Closes the innermost open `[`. The pair is protected, since a line break in a
    /// link label changes which definition it matches. Only skip a following resource
    /// if it parses as one. Ordinary parentheses can contain other inline constructs.
    private mutating func closeBracket(at index: Int, opener: Bracket?) -> Int {
        guard let opener else { return index + 1 }
        guard opener.isImage || opener.offset >= lastLinkEnd else { return index + 1 }
        let label = opener.offset ..< index + 1
        bracketPairs.append(label)
        protect(after: opener.offset, before: index)
        let paren = index + 1
        if paren < text.count, text[paren] == MarkdownUnit.openParen,
           let close = resourceEnd(after: paren)
        {
            // A definition elsewhere turns [^id](...) into a GFM footnote
            // followed by ordinary text. That changes both the enclosing
            // link's eligibility and the delimiters available inside (...).
            if text[opener.offset + 1] == MarkdownUnit.caret {
                isProtected = Array(repeating: true, count: breaks.count)
                return text.count
            }
            inlineLinkTexts.append(label)
            if !opener.isImage { lastLinkEnd = close + 1 }
            protect(after: paren, before: close)
            return close + 1
        }
        return index + 1
    }

    private mutating func recordDelimiterRun(at index: Int) -> Int {
        let end = runEnd(from: index)
        if let run = MarkdownDelimiterRun(in: text, from: index, to: end) {
            runs.append(run)
        }
        return end
    }

    // MARK: - Helpers

    private func runEnd(from index: Int) -> Int {
        var end = index
        while end < text.count, text[end] == text[index] {
            end += 1
        }
        return end
    }

    private func hasPrefix(_ prefix: String, at index: Int) -> Bool {
        let units = Array(prefix.utf16)
        return index + units.count <= text.count && Array(text[index ..< index + units.count]) == units
    }

    private func startsTagName(at index: Int) -> Bool {
        index < text.count && MarkdownUnit.isASCIILetter(text[index])
    }

    mutating func firstOccurrence(of terminator: [UInt16], from start: Int) -> Int? {
        if let missingFrom = missingTerminators[terminator], start >= missingFrom {
            return nil
        }
        var cursor = start
        while cursor + terminator.count <= text.count {
            if text[cursor] == terminator[0], Array(text[cursor ..< cursor + terminator.count]) == terminator {
                return cursor
            }
            cursor += 1
        }
        missingTerminators[terminator] = start
        return nil
    }

    /// Marks the line endings strictly between `start` and `end`.
    private mutating func protect(after start: Int, before end: Int) {
        for index in Self.breakIndices(in: breaks, after: start, before: end) {
            isProtected[index] = true
        }
    }

    /// Indices of the `breaks` offsets strictly between `start` and `end`.
    static func breakIndices(in breaks: [Int], after start: Int, before end: Int) -> Range<Int> {
        var low = 0
        var high = breaks.count
        while low < high {
            let middle = (low + high) / 2
            if breaks[middle] <= start {
                low = middle + 1
            } else {
                high = middle
            }
        }
        var upper = low
        while upper < breaks.count, breaks[upper] < end {
            upper += 1
        }
        return low ..< upper
    }
}
