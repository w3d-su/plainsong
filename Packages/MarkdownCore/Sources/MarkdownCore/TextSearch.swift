internal import SourceTextBuffers
import Foundation

public enum TextSearchCaseSensitivity: String, Sendable, Equatable, CaseIterable { case smart, sensitive, insensitive }

public struct TextSearchQuery: Sendable, Equatable {
    public let pattern: String, caseSensitivity: TextSearchCaseSensitivity, wholeWord: Bool
    public init(pattern: String, caseSensitivity: TextSearchCaseSensitivity = .smart, wholeWord: Bool = false) {
        self.pattern = pattern; self.caseSensitivity = caseSensitivity; self.wholeWord = wholeWord
    }
}

public struct TextSearchMatch: Sendable, Equatable {
    public let range: NSRange, line: Int, preview: String, previewMatchRange: NSRange
    public init(range: NSRange, line: Int, preview: String, previewMatchRange: NSRange) {
        self.range = range; self.line = line; self.preview = preview; self.previewMatchRange = previewMatchRange
    }
}

final class TextSearchInstrumentation {
    private(set) var literalCandidatesExamined = 0, lineUTF16UnitsVisited = 0
    private(set) var uncachedComposedUTF16UnitsVisited = 0, previewUTF16UnitsCopied = 0
    private(set) var literalSourceUTF16UnitsVisited = 0, literalKeyUTF16UnitsVisited = 0
    private(set) var wordSegmentationWindows = 0, wordSegmentationUTF16UnitsVisited = 0

    func recordCandidate() {
        literalCandidatesExamined += 1
    }

    func recordWordSegmentationWindow(length: Int) {
        wordSegmentationWindows += 1; wordSegmentationUTF16UnitsVisited += length
    }

    func recordLineVisit(length: Int) {
        lineUTF16UnitsVisited += length
    }

    func recordComposedSequenceLoad(length: Int) {
        uncachedComposedUTF16UnitsVisited += length
    }

    func recordPreviewCopy(length: Int) {
        previewUTF16UnitsCopied += length
    }

    func recordLiteralVisit(sourceLength: Int, keyLength: Int) {
        literalSourceUTF16UnitsVisited += sourceLength; literalKeyUTF16UnitsVisited += keyLength
    }
}

public enum TextSearchEngine {
    public static let maximumPatternUTF16Length = 256, defaultPreviewContextGraphemes = 40
    public static let maximumPreviewContextUTF16PerSide = 1024, previewEllipsis = "…"

    public static func matches(
        in text: String, query: TextSearchQuery, limit: Int,
        previewContextGraphemes: Int = defaultPreviewContextGraphemes
    ) -> [TextSearchMatch] {
        runMatches(in: text, query: query, limit: limit, contextGraphemes: previewContextGraphemes)
    }

    static func matches(
        in text: String, query: TextSearchQuery, limit: Int,
        previewContextGraphemes: Int = defaultPreviewContextGraphemes, instrumentation: TextSearchInstrumentation
    ) -> [TextSearchMatch] {
        runMatches(
            in: text, query: query, limit: limit,
            contextGraphemes: previewContextGraphemes, instrumentation: instrumentation
        )
    }

    static func runMatches(
        in text: String, query: TextSearchQuery, limit: Int,
        contextGraphemes: Int = defaultPreviewContextGraphemes,
        includePreview: Bool = true, instrumentation: TextSearchInstrumentation? = nil
    ) -> [TextSearchMatch] {
        guard limit > 0, !text.isEmpty, !query.pattern.isEmpty,
              query.pattern.utf16.count <= maximumPatternUTF16Length,
              !query.pattern.contains(where: \.isNewline) else { return [] }
        var scanner = TextSearchScanner(
            text: text, query: query, limit: limit, contextGraphemes: max(0, contextGraphemes),
            includePreview: includePreview, instrumentation: instrumentation
        )
        return scanner.matches()
    }
}

private struct TextSearchScanner {
    let query: TextSearchQuery, limit: Int, contextGraphemes: Int, includePreview: Bool
    private let text: String, storage: NSString, storageLength: Int
    private let instrumentation: TextSearchInstrumentation?
    private var lineCursor: TextSearchLineCursor?, composed: TextSearchComposedSequenceCache,
                literal: TextSearchLiteralCursor

    init(
        text: String, query: TextSearchQuery, limit: Int, contextGraphemes: Int,
        includePreview: Bool, instrumentation: TextSearchInstrumentation?
    ) {
        let storage = text as NSString, storageLength = storage.length
        self.text = text; self.query = query; self.limit = limit; self.contextGraphemes = contextGraphemes
        self.includePreview = includePreview
        self.storage = storage; self.storageLength = storageLength; self.instrumentation = instrumentation
        let caseSensitive = switch query.caseSensitivity {
        case .sensitive: true
        case .insensitive: false
        case .smart: query.pattern.unicodeScalars.contains {
                $0.properties.isUppercase || $0.properties.generalCategory == .titlecaseLetter
            }
        }
        let cursor = TextSearchLiteralCursor(
            text: text, storage: storage, pattern: query.pattern,
            caseSensitive: caseSensitive, wholeWord: query.wholeWord, instrumentation: instrumentation
        )
        literal = cursor
        composed = TextSearchComposedSequenceCache(
            storage: storage, storageLength: storageLength, isPureASCII: cursor.isPureASCII,
            instrumentation: instrumentation, utf16Units: cursor.utf16Units
        )
    }

    mutating func matches() -> [TextSearchMatch] {
        var results: [TextSearchMatch] = [], minLoc = 0
        results.reserveCapacity(min(limit, 64))
        while results.count < limit, minLoc < storageLength {
            guard let found = literal.next(minimumLocation: minLoc) else { break }
            instrumentation?.recordCandidate()
            if query.wholeWord, !TextSearchWordBoundary.isWholeWordMatch(
                found, storageLength: storageLength, composedSequences: &composed
            ) { minLoc = nextWholeWordLocation(after: found); continue }
            results.append(makeMatch(found))
            minLoc = found.location + max(found.length, 1)
        }
        return results
    }

    private mutating func nextWholeWordLocation(after rejected: NSRange) -> Int {
        let next = rejected.location + 1; guard next < storageLength else { return storageLength }
        let containing = composed.range(containing: next)
        if containing.location != next { return NSMaxRange(containing) }
        var loc = next
        while loc < storageLength {
            while loc < storageLength, TextSearchWordBoundary.isASCIIWord(composed.unit(at: loc - 1)),
                  TextSearchWordBoundary.isASCIIWord(composed.unit(at: loc))
            {
                loc += 1
            }
            guard loc < storageLength else { return storageLength }
            let prev = composed.range(containing: loc - 1); if !composed.isWordCharacter(in: prev) { return loc }
            let cur = composed.range(containing: loc)
            if composed.usesWordSegmentation(in: prev) || composed.usesWordSegmentation(in: cur) { return loc }
            loc = NSMaxRange(cur)
        }
        return storageLength
    }

    private mutating func makeMatch(_ range: NSRange) -> TextSearchMatch {
        if lineCursor == nil {
            lineCursor = TextSearchLineCursor(
                text: text, storage: storage, isASCII: literal.isPureASCII,
                utf16Units: literal.utf16Units, instrumentation: instrumentation
            )
        }
        lineCursor!.advance(to: range.location)
        let cursor = lineCursor!
        guard includePreview else {
            return TextSearchMatch(range: range, line: cursor.lineNumber, preview: "", previewMatchRange: NSRange(0, 0))
        }
        let lineRange = NSRange(cursor.contentStart, cursor.contentEnd - cursor.contentStart)
            .clipped(toUTF16Length: storageLength)
        let exact = range.clipped(toUTF16Length: storageLength), exactEnd = NSMaxRange(exact)
        let lineEnd = NSMaxRange(lineRange), cap = TextSearchEngine.maximumPreviewContextUTF16PerSide
        let encStart = exact
            .length > 0 ? max(composed.range(containing: exact.location).location, lineRange.location) : exact.location
        let encEnd = exact.length > 0 ? min(NSMaxRange(composed.range(containing: exactEnd - 1)), lineEnd) : exactEnd
        let encL = exact.location - encStart, encR = max(encStart, encEnd) - exactEnd
        let left = expandPreview(
            from: encL <= cap ? encStart : exact.location,
            to: lineRange.location,
            budget: cap - min(encL, cap),
            back: true
        )
        let right = expandPreview(
            from: encR <= cap ? max(encStart, encEnd) : exactEnd,
            to: lineEnd,
            budget: cap - min(encR, cap),
            back: false
        )
        instrumentation?.recordPreviewCopy(length: right - left)
        let lead = left > lineRange.location ? TextSearchEngine.previewEllipsis : ""
        let trail = right < lineEnd ? TextSearchEngine.previewEllipsis : ""
        return TextSearchMatch(
            range: range, line: cursor.lineNumber, preview: lead + storage.slice(left, right - left) + trail,
            previewMatchRange: NSRange((lead as NSString).length + exact.location - left, exact.length)
        )
    }

    private mutating func expandPreview(from start: Int, to limit: Int, budget: Int, back: Bool) -> Int {
        var cur = start, remG = contextGraphemes, remU = budget
        while remG > 0, remU > 0, back ? cur > limit : cur < limit {
            let next = back ? composed.range(containing: cur - 1).location : NSMaxRange(composed.range(containing: cur))
            let step = back ? cur - next : next - cur
            guard back ? next >= limit : next <= limit, step <= remU else { break }
            cur = next; remG -= 1; remU -= step
        }
        return cur
    }
}

private struct TextSearchLineCursor {
    let text: String, storage: NSString, isASCII: Bool, utf16Units: [UInt16]?
    let instrumentation: TextSearchInstrumentation?
    private(set) var lineNumber = 1, contentStart = 0, contentEnd = 0
    private var nextLineStart = 0

    init(
        text: String, storage: NSString, isASCII: Bool, utf16Units: [UInt16]?,
        instrumentation: TextSearchInstrumentation?
    ) {
        self.text = text; self.storage = storage; self.isASCII = isASCII
        self.utf16Units = utf16Units; self.instrumentation = instrumentation
        if storage.length > 0 { lineNumber = 0; advance(to: 0) }
    }

    mutating func advance(to loc: Int) {
        guard loc >= nextLineStart, nextLineStart < storage.length else { return }
        if isASCII,
           text.utf8
               .withContiguousStorageIfAvailable({ advanceASCII(bytes: $0, to: loc); return true }) == true { return }
        if let units = utf16Units { advanceUTF16(units: units, to: loc); return }
        advanceChunked(to: loc)
    }

    private mutating func advanceASCII(bytes: UnsafeBufferPointer<UInt8>, to loc: Int) {
        guard let base = bytes.baseAddress else { return }
        let start = nextLineStart, count = bytes.count
        var pos = start, lastStart = start
        while pos <= loc, pos < count {
            let nl = memchr(base + pos, 10, count - pos)
                .map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? count
            let term = memchr(base + pos, 13, nl - pos)
                .map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? nl
            lineNumber += 1
            let step = term < count && bytes[term] == 13 && term + 1 < count && bytes[term + 1] == 10 ? 2 : 1
            let next = term < count ? term + step : count
            if term >= loc || term == count {
                contentStart = lastStart; contentEnd = term; nextLineStart = next
                instrumentation?.recordLineVisit(length: nextLineStart - start); return
            }
            pos = next; lastStart = pos
        }
    }

    private mutating func advanceUTF16(units: [UInt16], to loc: Int) {
        let start = nextLineStart, count = units.count
        var pos = start
        while pos <= loc, pos < count {
            lineNumber += 1; contentStart = pos
            let end = units[pos...].firstIndex { $0 == 10 || $0 == 13 } ?? count
            contentEnd = end
            let step = end < count && units[end] == 13 && end + 1 < count && units[end + 1] == 10 ? 2 : 1
            nextLineStart = end < count ? end + step : count; pos = nextLineStart
        }
        instrumentation?.recordLineVisit(length: nextLineStart - start)
    }

    private mutating func advanceChunked(to loc: Int) {
        let total = storage.length, startVisited = nextLineStart
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 4096) { buf in
            while loc >= nextLineStart, nextLineStart < total {
                lineNumber += 1; contentStart = nextLineStart
                var pos = contentStart, foundEnd = total
                outer: while pos < total {
                    let count = min(total - pos, buf.count)
                    storage.getCharacters(buf.baseAddress!, range: NSRange(pos, count))
                    for idx in 0 ..< count where buf[idx] == 10 || buf[idx] == 13 {
                        foundEnd = pos + idx; break outer
                    }
                    pos += count
                }
                contentEnd = foundEnd
                let isCRLF = foundEnd + 1 < total && storage.character(at: foundEnd) == 13 && storage
                    .character(at: foundEnd + 1) == 10
                nextLineStart = foundEnd < total ? foundEnd + (isCRLF ? 2 : 1) : total
            }
        }
        instrumentation?.recordLineVisit(length: nextLineStart - startVisited)
    }
}
