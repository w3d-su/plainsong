internal import SourceTextBuffers
import Foundation

/// Case-matching policy for literal text search (Phase 3 workspace search, MarkdownCore core).
public enum TextSearchCaseSensitivity: String, Sendable, Equatable, CaseIterable { case smart, sensitive, insensitive }

/// A pure, file-agnostic literal search query.
public struct TextSearchQuery: Sendable, Equatable {
    public let pattern: String, caseSensitivity: TextSearchCaseSensitivity, wholeWord: Bool
    public init(pattern: String, caseSensitivity: TextSearchCaseSensitivity = .smart, wholeWord: Bool = false) {
        self.pattern = pattern
        self.caseSensitivity = caseSensitivity
        self.wholeWord = wholeWord
    }
}

/// One non-overlapping literal match inside a source string.
///
/// All ranges are UTF-16 `NSRange` values suitable for STTextView / TextKit selection.
public struct TextSearchMatch: Sendable, Equatable {
    public let range: NSRange, line: Int, preview: String, previewMatchRange: NSRange
    public init(range: NSRange, line: Int, preview: String, previewMatchRange: NSRange) {
        self.range = range
        self.line = line
        self.preview = preview
        self.previewMatchRange = previewMatchRange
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
        wordSegmentationWindows += 1
        wordSegmentationUTF16UnitsVisited += length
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
        literalSourceUTF16UnitsVisited += sourceLength
        literalKeyUTF16UnitsVisited += keyLength
    }
}

/// Synchronous, pure literal text matcher for MarkdownCore.
///
/// Scans left to right in near-linear time over the source. Does not implement regex and
/// never launches an external process.
public enum TextSearchEngine {
    public static let maximumPatternUTF16Length = 256, defaultPreviewContextGraphemes = 40
    public static let maximumPreviewContextUTF16PerSide = 1024, previewEllipsis = "…"

    /// Returns non-overlapping literal matches for `query` inside `text`, up to `limit`.
    ///
    /// - Empty, newline-containing, over-limit patterns and non-positive limits yield `[]`.
    /// - Matches are ordered left to right by UTF-16 location.
    /// - Line numbers are one-based and count LF and CRLF as a single line break.
    /// - Rejected whole-word hits advance to the next composed boundary whose predecessor
    ///   is not a word character; impossible starts inside one word are not enumerated.
    /// - Match length is whatever Foundation returns after case folding / canonical
    ///   equivalence; it is **not** assumed to equal the query’s UTF-16 length.
    /// - Preview context is bounded independently of match length. A match is never clipped.
    public static func matches(
        in text: String, query: TextSearchQuery, limit: Int,
        previewContextGraphemes: Int = defaultPreviewContextGraphemes
    ) -> [TextSearchMatch] {
        runMatches(
            in: text,
            query: query,
            limit: limit,
            contextGraphemes: previewContextGraphemes,
            instrumentation: nil
        )
    }

    /// Matches without a preview, for Find, which does not show one. `nil` when `isCancelled`
    /// stopped the scan, because a shortened list would look like a complete count.
    static func rangeMatches(
        in text: String, query: TextSearchQuery, limit: Int, isCancelled: () -> Bool
    ) -> [TextSearchMatch]? {
        guard isSearchable(text, query, limit) else { return [] }
        var scanner = TextSearchScanner(text: text, query: query, limit: limit)
        return scanner.matches(isCancelled: isCancelled) { scanner, range in
            TextSearchMatch(
                range: range, line: scanner.line(at: range.location).lineNumber,
                preview: "", previewMatchRange: NSRange(0, 0)
            )
        }
    }

    static func matches(
        in text: String, query: TextSearchQuery, limit: Int,
        previewContextGraphemes: Int = defaultPreviewContextGraphemes, instrumentation: TextSearchInstrumentation
    ) -> [TextSearchMatch] {
        runMatches(
            in: text,
            query: query,
            limit: limit,
            contextGraphemes: previewContextGraphemes,
            instrumentation: instrumentation
        )
    }

    private static func runMatches(
        in text: String, query: TextSearchQuery, limit: Int, contextGraphemes: Int,
        instrumentation: TextSearchInstrumentation?
    ) -> [TextSearchMatch] {
        guard isSearchable(text, query, limit) else { return [] }
        var scanner = TextSearchScanner(
            text: text, query: query, limit: limit, contextGraphemes: max(0, contextGraphemes),
            instrumentation: instrumentation
        )
        return scanner.matches { $0.makeMatch($1) } ?? []
    }

    private static func isSearchable(_ text: String, _ query: TextSearchQuery, _ limit: Int) -> Bool {
        limit > 0 && !text.isEmpty && !query.pattern.isEmpty
            && query.pattern.utf16.count <= maximumPatternUTF16Length
            && !query.pattern.contains(where: \.isNewline)
    }
}

private struct TextSearchScanner {
    let query: TextSearchQuery, limit: Int, contextGraphemes: Int
    private let text: String, storage: NSString, storageLength: Int
    private let instrumentation: TextSearchInstrumentation?
    private var lineCursor: TextSearchLineCursor?, composed: TextSearchComposedSequenceCache,
                literal: TextSearchLiteralCursor

    init(
        text: String, query: TextSearchQuery, limit: Int, contextGraphemes: Int = 0,
        instrumentation: TextSearchInstrumentation? = nil
    ) {
        let storage = text as NSString, storageLength = storage.length
        self.text = text
        self.query = query
        self.limit = limit
        self.contextGraphemes = contextGraphemes
        self.storage = storage
        self.storageLength = storageLength
        self.instrumentation = instrumentation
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

    mutating func matches(
        isCancelled: () -> Bool = { false }, make: (inout Self, NSRange) -> TextSearchMatch
    ) -> [TextSearchMatch]? {
        var results: [TextSearchMatch] = [], minLoc = 0, candidates = 0
        results.reserveCapacity(min(limit, 64))
        while results.count < limit, minLoc < storageLength {
            if candidates.isMultiple(of: 256), isCancelled() { return nil }
            candidates += 1
            guard let found = literal.next(minimumLocation: minLoc) else { break }
            instrumentation?.recordCandidate()
            if query.wholeWord, !TextSearchWordBoundary.isWholeWordMatch(
                found,
                storageLength: storageLength,
                composedSequences: &composed
            ) {
                minLoc = nextWholeWordLocation(after: found)
                continue
            }
            results.append(make(&self, found))
            minLoc = found.location + max(found.length, 1)
        }
        return results
    }

    private mutating func nextWholeWordLocation(after rejected: NSRange) -> Int {
        let next = rejected.location + 1
        guard next < storageLength else { return storageLength }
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
            let prev = composed.range(containing: loc - 1)
            if !composed.isWordCharacter(in: prev) { return loc }
            let cur = composed.range(containing: loc)
            if composed.usesWordSegmentation(in: prev) || composed.usesWordSegmentation(in: cur) { return loc }
            loc = NSMaxRange(cur)
        }
        return storageLength
    }

    /// Locations must not decrease from call to call.
    mutating func line(at location: Int) -> TextSearchLineCursor {
        var cursor = lineCursor ?? TextSearchLineCursor(
            text: text, storage: storage, isASCII: literal.isPureASCII,
            utf16Units: literal.utf16Units, instrumentation: instrumentation
        )
        cursor.advance(to: location)
        lineCursor = cursor
        return cursor
    }

    mutating func makeMatch(_ range: NSRange) -> TextSearchMatch {
        let cursor = line(at: range.location)
        let lineRange = NSRange(cursor.contentStart, cursor.contentEnd - cursor.contentStart)
            .clipped(toUTF16Length: storageLength)
        let exact = range.clipped(toUTF16Length: storageLength), lineEnd = NSMaxRange(lineRange)
        let encStart = exact.length > 0
            ? max(composed.range(containing: exact.location).location, lineRange.location)
            : exact.location
        let encEnd = exact.length > 0
            ? min(NSMaxRange(composed.range(containing: NSMaxRange(exact) - 1)), lineEnd)
            : NSMaxRange(exact)
        let cap = TextSearchEngine.maximumPreviewContextUTF16PerSide, exactEnd = NSMaxRange(exact)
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
            cur = next
            remG -= 1
            remU -= step
        }
        return cur
    }
}

private struct TextSearchLineCursor {
    let text: String, storage: NSString, isASCII: Bool, utf16Units: [UInt16]?
    let instrumentation: TextSearchInstrumentation?
    private(set) var lineNumber = 1, contentStart = 0, contentEnd = 0
    private var nextLineStart = 0
    /// The first line feed at or after the last scanned position. Text with other line endings may
    /// have none for a long way, so it is looked up once and not again for each line.
    private var nextLineFeed = -1

    init(
        text: String,
        storage: NSString,
        isASCII: Bool,
        utf16Units: [UInt16]?,
        instrumentation: TextSearchInstrumentation?
    ) {
        self.text = text
        self.storage = storage
        self.isASCII = isASCII
        self.utf16Units = utf16Units
        self.instrumentation = instrumentation
        if storage.length > 0 {
            lineNumber = 0
            advance(to: 0)
        }
    }

    mutating func advance(to loc: Int) {
        guard loc >= nextLineStart, nextLineStart < storage.length else { return }
        if isASCII,
           text.utf8
               .withContiguousStorageIfAvailable({
                   advanceASCII(bytes: $0, to: loc)
                   return true }) == true { return }
        if let units = utf16Units {
            advanceUTF16(units: units, to: loc)
            return
        }
        advanceChunked(to: loc)
    }

    private mutating func advanceASCII(bytes: UnsafeBufferPointer<UInt8>, to loc: Int) {
        guard let base = bytes.baseAddress else { return }
        let start = nextLineStart
        var pos = start, lastStart = start
        while pos <= loc, pos < bytes.count {
            if nextLineFeed < pos {
                nextLineFeed = memchr(base + pos, 10, bytes.count - pos)
                    .map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? bytes.count
            }
            let term: Int = memchr(base + pos, 13, nextLineFeed - pos)
                .map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? nextLineFeed
            lineNumber += 1
            let next = term < bytes.count
                ? term + (bytes[term] == 13 && term + 1 < bytes.count && bytes[term + 1] == 10 ? 2 : 1)
                : bytes.count
            if term >= loc || term == bytes.count {
                contentStart = lastStart
                contentEnd = term
                nextLineStart = next
                instrumentation?.recordLineVisit(length: nextLineStart - start)
                return
            }
            pos = next
            lastStart = pos
        }
    }

    private mutating func advanceUTF16(units: [UInt16], to loc: Int) {
        let start = nextLineStart
        var pos = start
        while pos <= loc, pos < units.count {
            lineNumber += 1
            contentStart = pos
            let end: Int = units[pos...].firstIndex { $0 == 10 || $0 == 13 } ?? units.count
            contentEnd = end
            nextLineStart = end < units.count
                ? end + (units[end] == 13 && end + 1 < units.count && units[end + 1] == 10 ? 2 : 1)
                : units.count
            pos = nextLineStart
        }
        instrumentation?.recordLineVisit(length: nextLineStart - start)
    }

    private mutating func advanceChunked(to loc: Int) {
        let total = storage.length, startVisited = nextLineStart
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 4096) { buf in
            while loc >= nextLineStart, nextLineStart < total {
                lineNumber += 1
                contentStart = nextLineStart
                var pos = contentStart, foundEnd = total
                outer: while pos < total {
                    let count = min(total - pos, buf.count)
                    storage.getCharacters(buf.baseAddress!, range: NSRange(pos, count))
                    for idx in 0 ..< count where buf[idx] == 10 || buf[idx] == 13 {
                        foundEnd = pos + idx
                        break outer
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
