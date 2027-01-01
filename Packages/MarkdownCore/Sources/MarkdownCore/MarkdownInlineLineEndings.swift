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
    let isProtected: [Bool], isInsideSpan: [Bool]

    init(paragraph: MarkdownParagraph, units: [UInt16], fileKind: FileKind, findsSpans: Bool) {
        var text: [UInt16] = [], breaks: [Int] = []
        breaks.reserveCapacity(max(0, paragraph.lines.count - 1))
        for (idx, line) in paragraph.lines.enumerated() {
            text.append(contentsOf: units[line.contentStart ..< line.end])
            if idx < paragraph.lines.count - 1 {
                breaks.append(text.count)
                text.append(0x0A)
            }
        }
        var scan = MarkdownInlineScan(text: text, breaks: breaks, fileKind: fileKind)
        scan.run()
        isProtected = scan.isProtected
        guard findsSpans else {
            isInsideSpan = Array(repeating: false, count: breaks.count)
            return
        }
        if let spans = MarkdownEmphasisMatcher.matchedSpans(
            runs: scan.runs, inlineLinkTexts: scan.inlineLinkTexts, bracketPairs: scan.bracketPairs
        ) {
            var inside = Array(repeating: false, count: breaks.count)
            for span in spans + scan.elementSpans {
                for idx in MarkdownInlineScan
                    .breakIndices(in: breaks, after: span.lowerBound, before: span.upperBound)
                {
                    inside[idx] = true
                }
            }
            isInsideSpan = inside
        } else { isInsideSpan = Array(repeating: true, count: breaks.count) }
    }
}

/// The left-to-right pass behind `MarkdownInlineLineEndings`. Each construct it skips
/// resumes the scan past its end, and each failed search for a closer is remembered,
/// so the pass stays linear in the paragraph's length.
struct MarkdownInlineScan {
    private static let commentOpen = Array("!--".utf16), commentClose = Array("-->".utf16)
    private static let commentShortClose = Array("->".utf16), piClose = Array("?>".utf16)
    private static let cdataOpen = Array("![CDATA[".utf16), cdataClose = Array("]]>".utf16)
    private static let gtClose: [UInt16] = [0x3E]

    private struct Bracket {
        let offset: Int
        let isImage: Bool
    }

    let text: [UInt16], breaks: [Int], fileKind: FileKind
    private(set) var isProtected: [Bool], runs: [MarkdownDelimiterRun] = []
    /// Closed `[…]` pairs in the order they close, so inner pairs come first.
    private(set) var bracketPairs: [Range<Int>] = [], inlineLinkTexts: [Range<Int>] = [],
                     elementSpans: [Range<Int>] = []
    private var lastLinkEnd = 0, openElements: [Int] = []
    /// Per backtick or dollar run length: the offset from which no closing run exists.
    private var unclosedRuns: [UInt16: [Int: Int]] = [:], missingTerminators: [[UInt16]: Int] = [:]
    private var titleClosers: [UInt16: (from: Int, at: Int?)] = [:]

    init(text: [UInt16], breaks: [Int], fileKind: FileKind) {
        self.text = text
        self.breaks = breaks
        self.fileKind = fileKind
        isProtected = Array(repeating: false, count: breaks.count)
    }

    mutating func run() {
        var idx = 0, openBrackets: [Bracket] = []
        while idx < text.count {
            guard let next = step(at: idx, openBrackets: &openBrackets)
            else {
                protect(after: idx, before: text.count)
                return
            }
            idx = next
        }
        for opened in openElements {
            elementSpans.append(opened ..< text.count)
        }
    }

    private mutating func step(at idx: Int, openBrackets: inout [Bracket]) -> Int? {
        switch text[idx] {
        case 0x5C: return idx + (idx + 1 < text.count && text[idx + 1].isASCIIPunctuation ? 2 : 1)
        case 0x60, 0x24: return skipCodeOrMath(at: idx)
        case 0x3C: return fileKind == .mdx ? skipMDX(at: idx) : skipHTML(at: idx)
        case 0x7B where fileKind == .mdx: return skipMDX(at: idx)
        case 0x21 where idx + 1 < text.count && text[idx + 1] == 0x5B:
            openBrackets.append(Bracket(offset: idx + 1, isImage: true))
            return idx + 2
        case 0x5B:
            openBrackets.append(Bracket(offset: idx, isImage: false))
            return idx + 1
        case 0x5D: return closeBracket(at: idx, opener: openBrackets.popLast())
        case 0x2A, 0x5F, 0x7E:
            let end = text.runEnd(from: idx)
            if let run = MarkdownDelimiterRun(in: text, from: idx, to: end) { runs.append(run) }
            return end
        default: return idx + 1
        }
    }

    /// A code span or remark-math inline math: a run of `` ` `` or `$` closed by the
    /// next run of the same length (CommonMark §6.1); an unclosed run is literal.
    private mutating func skipCodeOrMath(at index: Int) -> Int {
        let marker = text[index], openerEnd = text.runEnd(from: index), length = openerEnd - index
        if let unclosed = unclosedRuns[marker]?[length], openerEnd >= unclosed { return openerEnd }
        var cur = openerEnd
        while cur < text.count {
            guard text[cur] == marker else {
                cur += 1
                continue
            }
            let closerEnd = text.runEnd(from: cur)
            if closerEnd - cur == length {
                protect(after: index, before: closerEnd)
                return closerEnd
            }
            cur = closerEnd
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
        let term: [UInt16], searchStart: Int
        if text.hasPrefix(Self.commentOpen, at: next) {
            if index + 4 < text.count, text[index + 4] == 0x3E { return index + 5 }
            if text.hasPrefix(Self.commentShortClose, at: index + 4) { return index + 6 }
            (term, searchStart) = (Self.commentClose, index + 4)
        } else if text[next] == 0x3F {
            (term, searchStart) = (Self.piClose, index + 2)
        } else if text.hasPrefix(Self.cdataOpen, at: next) {
            (term, searchStart) = (Self.cdataClose, index + 9)
        } else if text[next] == 0x21, next + 1 < text.count, text[next + 1].isASCIILetter {
            (term, searchStart) = (Self.gtClose, next)
        } else { return next }
        guard let found = firstOccurrence(of: term, from: searchStart) else { return next }
        let end = found + term.count
        protect(after: index, before: end)
        return end
    }

    /// A JSX tag or `{…}` expression, through the unit that balances it; `nil` when
    /// nothing does. A `<` before whitespace is the less-than sign.
    private mutating func skipMDX(at index: Int) -> Int? {
        if text[index] == 0x3C {
            let next = index + 1 < text.count ? text[index + 1] : 0x0A
            if next.isSpaceOrTab || next == 0x0A { return index + 1 }
        }
        var bal = MarkdownMDXBalance(mode: .markup), cur = index
        repeat {
            cur = bal.step(text, at: cur, end: text.count)
        } while cur < text.count && !bal.isBalanced
        guard bal.isBalanced else {
            return nil
        }
        protect(after: index, before: cur)
        if text[index] == 0x3C {
            if text[index + 1] == 0x2F {
                if let opened = openElements.popLast() { elementSpans.append(opened ..< cur) }
            } else if cur - index < 2 || text[cur - 2] != 0x2F { openElements.append(index) }
        }
        return cur
    }

    /// Closes the innermost open `[`. The pair is protected, since a line break in a
    /// link label changes which definition it matches. Only skip a following resource
    /// if it parses as one. Ordinary parentheses can contain other inline constructs.
    private mutating func closeBracket(at index: Int, opener: Bracket?) -> Int {
        guard let opener, opener.isImage || opener.offset >= lastLinkEnd else { return index + 1 }
        let label = opener.offset ..< index + 1
        bracketPairs.append(label)
        protect(after: opener.offset, before: index)
        let paren = index + 1
        if paren < text.count, text[paren] == 0x28, let close = resourceEnd(after: paren) {
            if text[opener.offset + 1] == 0x5E {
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

    /// Marks the line endings strictly between `start` and `end`.
    private mutating func protect(after start: Int, before end: Int) {
        for idx in Self.breakIndices(in: breaks, after: start, before: end) {
            isProtected[idx] = true
        }
    }

    /// Indices of the `breaks` offsets strictly between `start` and `end`.
    static func breakIndices(in breaks: [Int], after start: Int, before end: Int) -> Range<Int> {
        let low = breaks.lowerBound { $0 > start }
        return low ..< (breaks[low...].firstIndex { $0 >= end } ?? breaks.count)
    }

    /// A failed tag may still be a URI or email autolink. Only those can consume a
    /// `>` after non-tag content, and neither can cross whitespace or another `<`.
    private mutating func tagOrAutolinkEnd(from start: Int) -> Int? {
        if let end = MarkdownHTMLScanner.tagEnd(
            in: text, afterLessThan: start, to: text.count, allowsNewline: true,
            findQuote: { self.firstOccurrence(of: [$0], from: $1) }
        ) { return end }
        var cur = start
        while cur < text.count, text[cur] > 0x20, text[cur] != 0x7F, text[cur] != 0x3C {
            if text[cur] == 0x3E { return MarkdownAutolinkMatcher.isAutolink(text[start ..< cur]) ? cur + 1 : nil }
            cur += 1
        }
        return nil
    }

    /// An inline link's destination and title (CommonMark §6.3) after the `(` at
    /// `paren`: the index of the `)` that ends them, or `nil` when they are not.
    private mutating func resourceEnd(after paren: Int) -> Int? {
        var cur = text.skipSpaces(from: paren + 1, to: text.count, includeLF: true)
        guard cur < text.count else { return nil }
        if text[cur] == 0x29 { return cur }
        guard let destEnd = text[cur] == 0x3C ? angleDestEnd(from: cur) : bareDestEnd(from: cur) else { return nil }
        cur = destEnd
        if cur < text.count, text[cur] == 0x29 { return cur }
        let titleStart = text.skipSpaces(from: cur, to: text.count, includeLF: true)
        guard titleStart > cur, titleStart < text.count else { return nil }
        cur = titleStart
        let opener = text[cur]
        if opener == 0x22 || opener == 0x27 || opener == 0x28 {
            guard let close = titleCloser(opener == 0x28 ? 0x29 : opener, from: cur + 1) else { return nil }
            cur = text.skipSpaces(from: close + 1, to: text.count, includeLF: true)
        }
        return cur < text.count && text[cur] == 0x29 ? cur : nil
    }

    private func angleDestEnd(from start: Int) -> Int? {
        var cur = start + 1
        while cur < text.count {
            switch text[cur] {
            case 0x3E: return cur + 1
            case 0x3C, 0x0A: return nil
            case 0x5C where cur + 1 < text.count && text[cur + 1] != 0x0A: cur += 1
            default: break
            }
            cur += 1
        }
        return nil
    }

    private func bareDestEnd(from start: Int) -> Int? {
        var cur = start, depth = 0
        while cur < text.count, text[cur] > 0x20, text[cur] != 0x7F {
            switch text[cur] {
            case 0x5C where cur + 1 < text.count && text[cur + 1].isASCIIPunctuation: cur += 1
            case 0x28:
                depth += 1
                if depth > 32 { return nil }
            case 0x29:
                if depth == 0 { return cur > start ? cur : nil }
                depth -= 1
            default: break
            }
            cur += 1
        }
        return depth == 0 && cur > start ? cur : nil
    }

    /// The first `closer` from `start` that no backslash escapes. A title starts after a
    /// space, so no search starts inside a run of backslashes, and a later search that
    /// starts before the closer an earlier one found finds that closer too.
    private mutating func titleCloser(_ closer: UInt16, from start: Int) -> Int? {
        if let last = titleClosers[closer], last.from <= start, start <= last.at ?? text.count { return last.at }
        var cur = start
        while cur < text.count, text[cur] != closer {
            cur += text[cur] == 0x5C ? 2 : 1
        }
        let found = cur < text.count ? cur : nil
        titleClosers[closer] = (start, found)
        return found
    }

    private mutating func firstOccurrence(of term: [UInt16], from start: Int) -> Int? {
        if let missing = missingTerminators[term], start >= missing { return nil }
        var cur = start
        while cur + term.count <= text.count {
            if text[cur] == term[0], text.hasPrefix(term, at: cur) { return cur }
            cur += 1
        }
        missingTerminators[term] = start
        return nil
    }
}
