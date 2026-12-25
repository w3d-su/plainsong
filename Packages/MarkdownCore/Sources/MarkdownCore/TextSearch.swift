import Foundation
internal import SourceTextBuffers

public enum TextSearchCaseSensitivity: String, Sendable, Equatable, CaseIterable {
    case smart
    case sensitive
    case insensitive
}

public struct TextSearchQuery: Sendable, Equatable {
    public let pattern: String
    public let caseSensitivity: TextSearchCaseSensitivity
    public let wholeWord: Bool

    public init(
        pattern: String,
        caseSensitivity: TextSearchCaseSensitivity = .smart,
        wholeWord: Bool = false
    ) {
        self.pattern = pattern
        self.caseSensitivity = caseSensitivity
        self.wholeWord = wholeWord
    }
}

public struct TextSearchMatch: Sendable, Equatable {
    public let range: NSRange
    public let line: Int
    public let preview: String
    public let previewMatchRange: NSRange

    public init(range: NSRange, line: Int, preview: String, previewMatchRange: NSRange) {
        self.range = range
        self.line = line
        self.preview = preview
        self.previewMatchRange = previewMatchRange
    }
}

enum TextSearchInputValidation {
    static func containsNewline(_ text: String) -> Bool {
        text.contains(where: \.isNewline)
    }
}

final class TextSearchInstrumentation {
    private(set) var literalCandidatesExamined = 0
    private(set) var lineUTF16UnitsVisited = 0
    private(set) var uncachedComposedUTF16UnitsVisited = 0
    private(set) var previewUTF16UnitsCopied = 0
    private(set) var literalSourceUTF16UnitsVisited = 0
    private(set) var literalKeyUTF16UnitsVisited = 0
    private(set) var wordSegmentationWindows = 0
    private(set) var wordSegmentationUTF16UnitsVisited = 0

    func recordCandidate() { literalCandidatesExamined += 1 }
    func recordWordSegmentationWindow(length: Int) {
        wordSegmentationWindows += 1
        wordSegmentationUTF16UnitsVisited += length
    }
    func recordLineVisit(length: Int) { lineUTF16UnitsVisited += length }
    func recordComposedSequenceLoad(length: Int) { uncachedComposedUTF16UnitsVisited += length }
    func recordPreviewCopy(length: Int) { previewUTF16UnitsCopied += length }
    func recordLiteralVisit(sourceLength: Int, keyLength: Int) {
        literalSourceUTF16UnitsVisited += sourceLength
        literalKeyUTF16UnitsVisited += keyLength
    }
}

public enum TextSearchEngine {
    public static let maximumPatternUTF16Length = 256
    public static let defaultPreviewContextGraphemes = 40
    public static let maximumPreviewContextUTF16PerSide = 1024
    public static let previewEllipsis = "…"

    public static func matches(
        in text: String,
        query: TextSearchQuery,
        limit: Int,
        previewContextGraphemes: Int = defaultPreviewContextGraphemes
    ) -> [TextSearchMatch] {
        guard isValidRequest(text: text, query: query, limit: limit) else { return [] }
        var scanner = TextSearchScanner(
            text: text, query: query, limit: limit,
            previewContextGraphemes: previewContextGraphemes, instrumentation: nil
        )
        return scanner.matches()
    }

    static func matches(
        in text: String,
        query: TextSearchQuery,
        limit: Int,
        previewContextGraphemes: Int = defaultPreviewContextGraphemes,
        instrumentation: TextSearchInstrumentation
    ) -> [TextSearchMatch] {
        guard isValidRequest(text: text, query: query, limit: limit) else { return [] }
        var scanner = TextSearchScanner(
            text: text, query: query, limit: limit,
            previewContextGraphemes: previewContextGraphemes, instrumentation: instrumentation
        )
        return scanner.matches()
    }

    private static func isValidRequest(text: String, query: TextSearchQuery, limit: Int) -> Bool {
        limit > 0 && !text.isEmpty && !query.pattern.isEmpty
            && query.pattern.utf16.count <= maximumPatternUTF16Length
            && !TextSearchInputValidation.containsNewline(query.pattern)
    }
}

private struct TextSearchScanner {
    let query: TextSearchQuery
    let limit: Int
    let contextGraphemes: Int
    private let text: String
    private let storage: NSString
    private let instrumentation: TextSearchInstrumentation?
    private var lineCursor: TextSearchLineCursor?
    private var composedSequences: TextSearchComposedSequenceCache
    private var literalMatches: TextSearchLiteralCursor

    init(
        text: String,
        query: TextSearchQuery,
        limit: Int,
        previewContextGraphemes: Int,
        instrumentation: TextSearchInstrumentation?
    ) {
        let storage = text as NSString
        self.text = text
        self.query = query
        self.limit = limit
        contextGraphemes = max(0, previewContextGraphemes)
        self.storage = storage
        self.instrumentation = instrumentation
        let caseSensitive = Self.resolvesCaseSensitive(query)
        let cursor = TextSearchLiteralCursor(
            text: text, storage: storage, pattern: query.pattern,
            caseSensitive: caseSensitive, wholeWord: query.wholeWord,
            instrumentation: instrumentation
        )
        literalMatches = cursor
        composedSequences = TextSearchComposedSequenceCache(
            storage: storage,
            instrumentation: instrumentation,
            utf16Units: cursor.utf16Units
        )
    }

    mutating func matches() -> [TextSearchMatch] {
        var results: [TextSearchMatch] = []
        results.reserveCapacity(min(limit, 64))
        var minimumLocation = 0
        while results.count < limit, minimumLocation < storage.length {
            guard let found = literalMatches.next(minimumLocation: minimumLocation) else { break }
            instrumentation?.recordCandidate()
            if query.wholeWord, !TextSearchWordBoundary.isWholeWordMatch(
                found, storage: storage, composedSequences: &composedSequences
            ) {
                minimumLocation = nextWholeWordSearchLocation(after: found)
                continue
            }
            results.append(makeMatch(found))
            minimumLocation = found.location + max(found.length, 1)
        }
        return results
    }

    private static func resolvesCaseSensitive(_ query: TextSearchQuery) -> Bool {
        switch query.caseSensitivity {
        case .sensitive: true
        case .insensitive: false
        case .smart:
            query.pattern.unicodeScalars.contains {
                $0.properties.isUppercase || $0.properties.generalCategory == .titlecaseLetter
            }
        }
    }

    private mutating func nextWholeWordSearchLocation(after rejected: NSRange) -> Int {
        let nextLocation = rejected.location + 1
        guard nextLocation < storage.length else { return storage.length }
        let containing = composedSequences.range(containing: nextLocation)
        if containing.location != nextLocation { return NSMaxRange(containing) }
        var location = nextLocation
        while location < storage.length {
            while location < storage.length,
                  Self.isASCIIWord(composedSequences.unit(at: location - 1)),
                  Self.isASCIIWord(composedSequences.unit(at: location))
            {
                location += 1
            }
            guard location < storage.length else { return storage.length }
            let previous = composedSequences.range(containing: location - 1)
            if !composedSequences.isWordCharacter(in: previous) { return location }
            let current = composedSequences.range(containing: location)
            if composedSequences.usesWordSegmentation(in: previous)
                || composedSequences.usesWordSegmentation(in: current)
            {
                return location
            }
            location = NSMaxRange(current)
        }
        return storage.length
    }

    private static func isASCIIWord(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95
    }

    private mutating func makeMatch(_ range: NSRange) -> TextSearchMatch {
        if lineCursor == nil {
            lineCursor = TextSearchLineCursor(
                text: text, storage: storage, isASCII: literalMatches.isPureASCII,
                utf16Units: literalMatches.utf16Units, instrumentation: instrumentation
            )
        }
        lineCursor!.advance(toMatchLocation: range.location)
        let cursor = lineCursor!
        let snippet = TextSearchPreview.make(
            TextSearchPreviewRequest(
                storage: storage, matchRange: range,
                lineRange: NSRange(location: cursor.contentStart, length: cursor.contentEnd - cursor.contentStart),
                contextGraphemes: contextGraphemes, instrumentation: instrumentation
            ),
            composedSequences: &composedSequences
        )
        return TextSearchMatch(
            range: range, line: cursor.lineNumber, preview: snippet.preview, previewMatchRange: snippet.matchRange
        )
    }
}

private struct TextSearchLineCursor {
    let text: String
    let storage: NSString
    let isASCII: Bool
    let utf16Units: [UInt16]?
    let instrumentation: TextSearchInstrumentation?
    private(set) var lineNumber = 1
    private(set) var contentStart = 0
    private(set) var contentEnd = 0
    private var nextLineStart = 0

    init(
        text: String, storage: NSString, isASCII: Bool,
        utf16Units: [UInt16]?, instrumentation: TextSearchInstrumentation?
    ) {
        self.text = text
        self.storage = storage
        self.isASCII = isASCII
        self.utf16Units = utf16Units
        self.instrumentation = instrumentation
        advanceLineBounds(from: 0)
    }

    mutating func advance(toMatchLocation location: Int) {
        guard location >= nextLineStart, nextLineStart < storage.length else { return }
        if isASCII, text.utf8.withContiguousStorageIfAvailable({ bytes -> Bool in
            advanceASCII(bytes: bytes, to: location)
            return true
        }) == true {
            return
        }
        if let units = utf16Units {
            advanceUTF16(units: units, to: location)
            return
        }
        advanceChunked(to: location)
    }

    private mutating func advanceASCII(bytes: UnsafeBufferPointer<UInt8>, to location: Int) {
        guard let base = bytes.baseAddress else { return }
        let start = nextLineStart
        var pos = start
        var lastLineStart = start
        while pos <= location, pos < bytes.count {
            let nl = memchr(base + pos, 10, bytes.count - pos).map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? bytes.count
            let cr = memchr(base + pos, 13, nl - pos).map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? nl
            let term = min(nl, cr)
            if term >= location || term == bytes.count {
                lineNumber += 1
                contentStart = lastLineStart
                contentEnd = term
                nextLineStart = term < bytes.count
                    ? (bytes[term] == 13 && term + 1 < bytes.count && bytes[term + 1] == 10 ? term + 2 : term + 1)
                    : bytes.count
                instrumentation?.recordLineVisit(length: nextLineStart - start)
                return
            }
            lineNumber += 1
            pos = (bytes[term] == 13 && term + 1 < bytes.count && bytes[term + 1] == 10) ? term + 2 : term + 1
            lastLineStart = pos
        }
    }

    private mutating func advanceUTF16(units: [UInt16], to location: Int) {
        let start = nextLineStart
        var pos = start
        while pos <= location, pos < units.count {
            lineNumber += 1
            contentStart = pos
            var end = pos
            while end < units.count, units[end] != 10, units[end] != 13 { end += 1 }
            contentEnd = end
            nextLineStart = end < units.count
                ? (units[end] == 13 && end + 1 < units.count && units[end + 1] == 10 ? end + 2 : end + 1)
                : units.count
            pos = nextLineStart
        }
        instrumentation?.recordLineVisit(length: nextLineStart - start)
    }

    private mutating func advanceChunked(to location: Int) {
        let total = storage.length
        let startVisited = nextLineStart
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 4096) { buf in
            var pos = nextLineStart
            while location >= nextLineStart, nextLineStart < total {
                lineNumber += 1
                contentStart = nextLineStart
                pos = contentStart
                var foundEnd = total
                outer: while pos < total {
                    let count = min(total - pos, buf.count)
                    storage.getCharacters(buf.baseAddress!, range: NSRange(location: pos, length: count))
                    for idx in 0 ..< count where buf[idx] == 10 || buf[idx] == 13 {
                        foundEnd = pos + idx
                        break outer
                    }
                    pos += count
                }
                contentEnd = foundEnd
                if foundEnd < total {
                    let isCRLF = storage.character(at: foundEnd) == 13
                        && foundEnd + 1 < total && storage.character(at: foundEnd + 1) == 10
                    nextLineStart = foundEnd + (isCRLF ? 2 : 1)
                } else {
                    nextLineStart = total
                }
            }
        }
        instrumentation?.recordLineVisit(length: nextLineStart - startVisited)
    }

    private mutating func advanceLineBounds(from start: Int) {
        let total = storage.length
        guard start < total else {
            contentEnd = total
            nextLineStart = total
            return
        }
        if isASCII, text.utf8.withContiguousStorageIfAvailable({ bytes -> Bool in
            guard let base = bytes.baseAddress else { return false }
            let nl = memchr(base + start, 10, bytes.count - start)
                .map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? bytes.count
            let cr = memchr(base + start, 13, nl - start)
                .map { base.distance(to: $0.assumingMemoryBound(to: UInt8.self)) } ?? nl
            contentEnd = min(nl, cr)
            nextLineStart = contentEnd < bytes.count
                ? (bytes[contentEnd] == 13 && contentEnd + 1 < bytes.count && bytes[contentEnd + 1] == 10
                    ? contentEnd + 2 : contentEnd + 1)
                : bytes.count
            instrumentation?.recordLineVisit(length: nextLineStart - start)
            return true
        }) == true { return }

        var end = start
        if let units = utf16Units {
            while end < units.count, units[end] != 10, units[end] != 13 { end += 1 }
            contentEnd = end
            nextLineStart = end < units.count
                ? (units[end] == 13 && end + 1 < units.count && units[end + 1] == 10 ? end + 2 : end + 1)
                : units.count
        } else {
            while end < total {
                let unit = storage.character(at: end)
                if unit == 10 || unit == 13 { break }
                end += 1
            }
            contentEnd = end
            nextLineStart = end < total
                ? (storage.character(at: end) == 13 && end + 1 < total && storage.character(at: end + 1) == 10
                    ? end + 2 : end + 1)
                : total
        }
        instrumentation?.recordLineVisit(length: nextLineStart - start)
    }
}
