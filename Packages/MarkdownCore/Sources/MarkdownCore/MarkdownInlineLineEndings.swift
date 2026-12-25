import Foundation

struct MarkdownInlineLineEndings {
    let isProtected: [Bool]
    let isInsideSpan: [Bool]

    init(paragraph: MarkdownParagraph, units: [UInt16], fileKind: FileKind, findsSpans: Bool) {
        var text: [UInt16] = []
        var breaks: [Int] = []
        breaks.reserveCapacity(max(0, paragraph.lines.count - 1))
        for (idx, line) in paragraph.lines.enumerated() {
            text.append(contentsOf: units[line.contentStart ..< line.end])
            if idx < paragraph.lines.count - 1 {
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
                runs: scan.runs, inlineLinkTexts: scan.inlineLinkTexts, bracketPairs: scan.bracketPairs
            ) {
                for span in spans + scan.elementSpans {
                    for idx in MarkdownInlineScan.breakIndices(
                        in: breaks, after: span.lowerBound, before: span.upperBound
                    ) {
                        inside[idx] = true
                    }
                }
            } else {
                inside = Array(repeating: true, count: breaks.count)
            }
        }
        isInsideSpan = inside
    }
}

struct MarkdownInlineScan {
    private static let commentOpen = Array("!--".utf16)
    private static let commentClose = Array("-->".utf16)
    private static let commentShortClose = Array("->".utf16)
    private static let piClose = Array("?>".utf16)
    private static let cdataOpen = Array("![CDATA[".utf16)
    private static let cdataClose = Array("]]>".utf16)
    private static let gtClose: [UInt16] = [MarkdownUnit.greaterThan]

    private struct Bracket { let offset: Int; let isImage: Bool }

    let text: [UInt16]
    let breaks: [Int]
    let fileKind: FileKind
    private(set) var isProtected: [Bool]
    private(set) var runs: [MarkdownDelimiterRun] = []
    private(set) var bracketPairs: [Range<Int>] = []
    private(set) var inlineLinkTexts: [Range<Int>] = []
    private(set) var elementSpans: [Range<Int>] = []
    private var lastLinkEnd = 0
    private var openElements: [Int] = []
    private var unclosedRuns: [UInt16: [Int: Int]] = [:]
    private var missingTerminators: [[UInt16]: Int] = [:]
    private var titleClosers: [UInt16: (from: Int, at: Int?)] = [:]

    init(text: [UInt16], breaks: [Int], fileKind: FileKind) {
        self.text = text
        self.breaks = breaks
        self.fileKind = fileKind
        isProtected = Array(repeating: false, count: breaks.count)
    }

    mutating func run() {
        var idx = 0
        var openBrackets: [Bracket] = []
        while idx < text.count {
            guard let next = step(at: idx, openBrackets: &openBrackets) else {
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
        case MarkdownUnit.backslash:
            return idx + (idx + 1 < text.count && MarkdownUnit.isASCIIPunctuation(text[idx + 1]) ? 2 : 1)
        case MarkdownUnit.backtick, MarkdownUnit.dollar:
            return skipCodeOrMath(at: idx)
        case MarkdownUnit.lessThan:
            return fileKind == .mdx ? skipMDX(at: idx) : skipHTML(at: idx)
        case MarkdownUnit.openBrace where fileKind == .mdx:
            return skipMDX(at: idx)
        case MarkdownUnit.exclamation where idx + 1 < text.count && text[idx + 1] == MarkdownUnit.openBracket:
            openBrackets.append(Bracket(offset: idx + 1, isImage: true))
            return idx + 2
        case MarkdownUnit.openBracket:
            openBrackets.append(Bracket(offset: idx, isImage: false))
            return idx + 1
        case MarkdownUnit.closeBracket:
            return closeBracket(at: idx, opener: openBrackets.popLast())
        case MarkdownUnit.asterisk, MarkdownUnit.underscore, MarkdownUnit.tilde:
            let end = runEnd(from: idx)
            if let run = MarkdownDelimiterRun(in: text, from: idx, to: end) { runs.append(run) }
            return end
        default:
            return idx + 1
        }
    }

    private mutating func skipCodeOrMath(at index: Int) -> Int {
        let marker = text[index]
        let openerEnd = runEnd(from: index)
        let length = openerEnd - index
        if let unclosedFrom = unclosedRuns[marker]?[length], openerEnd >= unclosedFrom { return openerEnd }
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

    private mutating func skipHTML(at index: Int) -> Int {
        let next = index + 1
        guard next < text.count else { return next }
        if let end = tagOrAutolinkEnd(from: next) {
            protect(after: index, before: end)
            return end
        }
        let terminator: [UInt16]
        let searchStart: Int
        if hasUnits(Self.commentOpen, at: next) {
            if index + 4 < text.count, text[index + 4] == MarkdownUnit.greaterThan { return index + 5 }
            if hasUnits(Self.commentShortClose, at: index + 4) { return index + 6 }
            (terminator, searchStart) = (Self.commentClose, index + 4)
        } else if text[next] == MarkdownUnit.question {
            (terminator, searchStart) = (Self.piClose, index + 2)
        } else if hasUnits(Self.cdataOpen, at: next) {
            (terminator, searchStart) = (Self.cdataClose, index + 9)
        } else if text[next] == MarkdownUnit.exclamation, next + 1 < text.count,
                  MarkdownUnit.isASCIILetter(text[next + 1])
        {
            (terminator, searchStart) = (Self.gtClose, next)
        } else {
            return next
        }
        guard let found = firstOccurrence(of: terminator, from: searchStart) else { return next }
        let end = found + terminator.count
        protect(after: index, before: end)
        return end
    }

    private mutating func skipMDX(at index: Int) -> Int? {
        if text[index] == MarkdownUnit.lessThan {
            let next = index + 1 < text.count ? text[index + 1] : MarkdownUnit.lineFeed
            if MarkdownUnit.isSpaceOrTab(next) || next == MarkdownUnit.lineFeed { return index + 1 }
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
            if text[index + 1] == MarkdownUnit.slash {
                if let opened = openElements.popLast() { elementSpans.append(opened ..< cursor) }
            } else if cursor - index < 2 || text[cursor - 2] != MarkdownUnit.slash {
                openElements.append(index)
            }
        }
        return cursor
    }

    private mutating func closeBracket(at index: Int, opener: Bracket?) -> Int {
        guard let opener, opener.isImage || opener.offset >= lastLinkEnd else { return index + 1 }
        let label = opener.offset ..< index + 1
        bracketPairs.append(label)
        protect(after: opener.offset, before: index)
        let paren = index + 1
        if paren < text.count, text[paren] == MarkdownUnit.openParen, let close = resourceEnd(after: paren) {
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

    private mutating func protect(after start: Int, before end: Int) {
        for idx in Self.breakIndices(in: breaks, after: start, before: end) {
            isProtected[idx] = true
        }
    }

    static func breakIndices(in breaks: [Int], after start: Int, before end: Int) -> Range<Int> {
        var low = 0
        var high = breaks.count
        while low < high {
            let mid = (low + high) / 2
            if breaks[mid] <= start { low = mid + 1 } else { high = mid }
        }
        var upper = low
        while upper < breaks.count, breaks[upper] < end {
            upper += 1
        }
        return low ..< upper
    }
}

private extension MarkdownInlineScan {
    mutating func tagOrAutolinkEnd(from start: Int) -> Int? {
        if MarkdownUnit.isASCIILetter(text[start]), let end = openTagEnd(nameStart: start) { return end }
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
                return MarkdownAutolinkMatcher.isAutolink(text[start ..< cursor]) ? cursor + 1 : nil
            }
            cursor += 1
        }
        return nil
    }

    mutating func openTagEnd(nameStart: Int) -> Int? {
        var cursor = nameStart
        while cursor < text.count, MarkdownParagraphScanner.isTagNameUnit(text[cursor]) {
            cursor += 1
        }
        while true {
            let spacesStart = cursor
            cursor = skipWhitespace(from: cursor)
            guard cursor < text.count else { return nil }
            if text[cursor] == MarkdownUnit.greaterThan { return cursor + 1 }
            if text[cursor] == MarkdownUnit.slash {
                return cursor + 1 < text.count && text[cursor + 1] == MarkdownUnit.greaterThan ? cursor + 2 : nil
            }
            guard cursor > spacesStart, let attrEnd = attributeEnd(at: cursor) else { return nil }
            cursor = attrEnd
        }
    }

    mutating func attributeEnd(at start: Int) -> Int? {
        let first = text[start]
        guard MarkdownUnit.isASCIILetter(first) || first == MarkdownUnit.underscore || first == MarkdownUnit.colon
        else { return nil }
        var cursor = start + 1
        while cursor < text.count, MarkdownParagraphScanner.isAttributeNameUnit(text[cursor]) {
            cursor += 1
        }
        var valStart = skipWhitespace(from: cursor)
        guard valStart < text.count, text[valStart] == MarkdownUnit.equals else { return cursor }
        valStart = skipWhitespace(from: valStart + 1)
        guard valStart < text.count else { return nil }
        let quote = text[valStart]
        if quote == MarkdownUnit.quote || quote == MarkdownUnit.apostrophe {
            return firstOccurrence(of: [quote], from: valStart + 1).map { $0 + 1 }
        }
        var valEnd = valStart
        while valEnd < text.count, !MarkdownUnit.isSpaceOrTab(text[valEnd]),
              text[valEnd] != MarkdownUnit.lineFeed, !MarkdownParagraphScanner.endsUnquotedValue(text[valEnd])
        {
            valEnd += 1
        }
        return valEnd > valStart ? valEnd : nil
    }

    mutating func resourceEnd(after paren: Int) -> Int? {
        var cursor = skipWhitespace(from: paren + 1)
        guard cursor < text.count else { return nil }
        if text[cursor] == MarkdownUnit.closeParen { return cursor }
        guard let destEnd = destinationEnd(from: cursor) else { return nil }
        cursor = destEnd
        if cursor < text.count, text[cursor] == MarkdownUnit.closeParen { return cursor }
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

    func destinationEnd(from start: Int) -> Int? {
        if text[start] == MarkdownUnit.lessThan { return angleDestinationEnd(from: start) }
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

    func angleDestinationEnd(from start: Int) -> Int? {
        var cursor = start + 1
        while cursor < text.count {
            switch text[cursor] {
            case MarkdownUnit.greaterThan: return cursor + 1
            case MarkdownUnit.lessThan, MarkdownUnit.lineFeed: return nil
            case MarkdownUnit.backslash:
                if cursor + 1 < text.count, text[cursor + 1] != MarkdownUnit.lineFeed { cursor += 1 }
            default: break
            }
            cursor += 1
        }
        return nil
    }

    mutating func titleCloser(_ closer: UInt16, from start: Int) -> Int? {
        if let last = titleClosers[closer], last.from <= start, start <= last.at ?? text.count { return last.at }
        var cursor = start
        while cursor < text.count, text[cursor] != closer {
            cursor += text[cursor] == MarkdownUnit.backslash ? 2 : 1
        }
        let found = cursor < text.count ? cursor : nil
        titleClosers[closer] = (start, found)
        return found
    }

    func runEnd(from index: Int) -> Int {
        var end = index
        while end < text.count, text[end] == text[index] {
            end += 1
        }
        return end
    }

    func hasUnits(_ target: [UInt16], at index: Int) -> Bool {
        index + target.count <= text.count && text[index ..< index + target.count].elementsEqual(target)
    }

    mutating func firstOccurrence(of terminator: [UInt16], from start: Int) -> Int? {
        if let missingFrom = missingTerminators[terminator], start >= missingFrom { return nil }
        var cursor = start
        while cursor + terminator.count <= text.count {
            if text[cursor] == terminator[0], text[cursor ..< cursor + terminator.count].elementsEqual(terminator) {
                return cursor
            }
            cursor += 1
        }
        missingTerminators[terminator] = start
        return nil
    }

    func skipWhitespace(from start: Int) -> Int {
        var cursor = start
        while cursor < text.count, MarkdownUnit.isSpaceOrTab(text[cursor]) || text[cursor] == MarkdownUnit.lineFeed {
            cursor += 1
        }
        return cursor
    }
}
