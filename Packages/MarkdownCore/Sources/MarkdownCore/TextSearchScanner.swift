import Foundation

final class TextSearchInstrumentation {
    private(set) var literalCandidatesExamined = 0
    private(set) var lineUTF16UnitsVisited = 0
    private(set) var uncachedComposedUTF16UnitsVisited = 0
    private(set) var previewUTF16UnitsCopied = 0
    private(set) var literalSourceUTF16UnitsVisited = 0
    private(set) var literalKeyUTF16UnitsVisited = 0
    private(set) var wordSegmentationWindows = 0
    private(set) var wordSegmentationUTF16UnitsVisited = 0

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

struct TextSearchScanner {
    let query: TextSearchQuery
    let limit: Int
    let contextGraphemes: Int

    private let source: TextSearchSource
    private let instrumentation: TextSearchInstrumentation?
    private var lineCursor: TextSearchLineCursor?
    private var literalMatches: TextSearchLiteralCursor

    init(
        text: String,
        query: TextSearchQuery,
        limit: Int,
        previewContextGraphemes: Int,
        instrumentation: TextSearchInstrumentation?
    ) {
        let source = TextSearchSource(text)
        self.query = query
        self.limit = limit
        contextGraphemes = max(0, previewContextGraphemes)
        self.source = source
        self.instrumentation = instrumentation
        let caseSensitive = Self.resolvesCaseSensitive(query)
        literalMatches = TextSearchLiteralCursor(
            source: source,
            pattern: query.pattern,
            caseSensitive: caseSensitive,
            wholeWord: query.wholeWord,
            instrumentation: instrumentation
        )
    }

    mutating func matches() -> [TextSearchMatch] {
        guard var found = literalMatches.next(minimumLocation: 0) else { return [] }
        // Reading by offset starts here: a text without any literal hit never needs `source.storage`.
        var composedSequences = TextSearchComposedSequenceCache(
            storage: source.storage,
            instrumentation: instrumentation
        )
        let length = source.storage.length
        var results: [TextSearchMatch] = []
        results.reserveCapacity(min(limit, 64))

        while true {
            instrumentation?.recordCandidate()
            let minimumLocation: Int
            if query.wholeWord, !isWholeWord(found, in: &composedSequences) {
                minimumLocation = nextWholeWordSearchLocation(after: found, in: &composedSequences)
            } else {
                results.append(makeMatch(found, in: &composedSequences))
                minimumLocation = found.location + max(found.length, 1)
            }

            guard results.count < limit,
                  minimumLocation < length,
                  let next = literalMatches.next(minimumLocation: minimumLocation)
            else { return results }
            found = next
        }
    }

    private static func resolvesCaseSensitive(_ query: TextSearchQuery) -> Bool {
        switch query.caseSensitivity {
        case .sensitive:
            true
        case .insensitive:
            false
        case .smart:
            query.pattern.unicodeScalars.contains { scalar in
                scalar.properties.isUppercase
                    || scalar.properties.generalCategory == .titlecaseLetter
            }
        }
    }

    private func isWholeWord(
        _ range: NSRange,
        in composedSequences: inout TextSearchComposedSequenceCache
    ) -> Bool {
        TextSearchWordBoundary.isWholeWordMatch(
            range,
            storage: source.storage,
            composedSequences: &composedSequences
        )
    }

    private func nextWholeWordSearchLocation(
        after rejected: NSRange,
        in composedSequences: inout TextSearchComposedSequenceCache
    ) -> Int {
        let storage = source.storage
        let nextLocation = rejected.location + 1
        guard nextLocation < storage.length else { return storage.length }

        let containing = composedSequences.range(containing: nextLocation)
        if containing.location != nextLocation {
            return NSMaxRange(containing)
        }

        // A valid whole-word match must begin at this composed boundary with a
        // non-word predecessor, or where word segmentation may break a script written
        // without spaces. Restarting there also keeps Foundation from preferring a later
        // collation-equivalent hit over an earlier valid one.
        return findNextEligibleWholeWordStart(from: nextLocation, in: &composedSequences)
    }

    private func findNextEligibleWholeWordStart(
        from start: Int,
        in composedSequences: inout TextSearchComposedSequenceCache
    ) -> Int {
        let storage = source.storage
        var location = start
        while location < storage.length {
            while location < storage.length,
                  Self.isASCIIWord(storage.character(at: location - 1)),
                  Self.isASCIIWord(storage.character(at: location))
            {
                location += 1
            }
            guard location < storage.length else { return storage.length }

            let previous = composedSequences.range(containing: location - 1)
            if !TextSearchWordBoundary.isWordCharacter(in: previous, storage: storage) {
                return location
            }
            let current = composedSequences.range(containing: location)
            if TextSearchWordBoundary.usesWordSegmentation(in: previous, storage: storage)
                || TextSearchWordBoundary.usesWordSegmentation(in: current, storage: storage)
            {
                return location
            }

            location = NSMaxRange(current)
        }
        return storage.length
    }

    private static func isASCIIWord(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57)
            || (unit >= 65 && unit <= 90)
            || (unit >= 97 && unit <= 122)
            || unit == 95
    }

    private mutating func makeMatch(
        _ range: NSRange,
        in composedSequences: inout TextSearchComposedSequenceCache
    ) -> TextSearchMatch {
        let storage = source.storage
        if lineCursor == nil {
            lineCursor = TextSearchLineCursor(storage: storage, instrumentation: instrumentation)
        }
        lineCursor?.advance(toMatchLocation: range.location)
        guard let lineCursor else {
            preconditionFailure("line cursor must exist before building a search match")
        }
        let request = TextSearchPreviewRequest(
            storage: storage,
            matchRange: range,
            lineRange: NSRange(
                location: lineCursor.contentStart,
                length: lineCursor.contentEnd - lineCursor.contentStart
            ),
            contextGraphemes: contextGraphemes,
            instrumentation: instrumentation
        )
        let snippet = TextSearchPreview.make(request, composedSequences: &composedSequences)
        return TextSearchMatch(
            range: range,
            line: lineCursor.lineNumber,
            preview: snippet.preview,
            previewMatchRange: snippet.matchRange
        )
    }
}

struct TextSearchLineCursor {
    private var units: TextSearchUnitReader
    let instrumentation: TextSearchInstrumentation?
    private(set) var lineNumber = 1
    private(set) var contentStart = 0
    private(set) var contentEnd = 0
    private var nextLineStart = 0

    init(storage: NSString, instrumentation: TextSearchInstrumentation?) {
        units = TextSearchUnitReader(storage)
        self.instrumentation = instrumentation
        let bounds = lineBounds(from: 0)
        contentEnd = bounds.contentEnd
        nextLineStart = bounds.nextLineStart
    }

    mutating func advance(toMatchLocation location: Int) {
        while location >= nextLineStart, nextLineStart < units.length {
            lineNumber += 1
            contentStart = nextLineStart
            let bounds = lineBounds(from: contentStart)
            contentEnd = bounds.contentEnd
            nextLineStart = bounds.nextLineStart
        }
    }

    private mutating func lineBounds(from start: Int) -> (contentEnd: Int, nextLineStart: Int) {
        guard start < units.length else { return (units.length, units.length) }

        var contentEnd = start
        while contentEnd < units.length {
            let unit = units.unit(at: contentEnd)
            if unit == 10 || unit == 13 { break }
            contentEnd += 1
        }

        let nextLineStart = lineTerminatorEnd(from: contentEnd)
        instrumentation?.recordLineVisit(length: nextLineStart - start)
        return (contentEnd, nextLineStart)
    }

    private mutating func lineTerminatorEnd(from contentEnd: Int) -> Int {
        guard contentEnd < units.length else { return contentEnd }
        guard units.unit(at: contentEnd) == 13 else { return contentEnd + 1 }

        let afterCarriageReturn = contentEnd + 1
        if afterCarriageReturn < units.length, units.unit(at: afterCarriageReturn) == 10 {
            return afterCarriageReturn + 1
        }
        return afterCarriageReturn
    }
}
