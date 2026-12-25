import Foundation

struct TextSearchPreviewSnippet {
    let preview: String
    let matchRange: NSRange
}

struct TextSearchPreviewRequest {
    let storage: NSString
    let matchRange: NSRange
    let lineRange: NSRange
    let contextGraphemes: Int
    let instrumentation: TextSearchInstrumentation?
}

enum TextSearchPreview {
    static func make(
        _ request: TextSearchPreviewRequest,
        composedSequences: inout TextSearchComposedSequenceCache
    ) -> TextSearchPreviewSnippet {
        let lineRange = request.lineRange.clipped(toUTF16Length: request.storage.length)
        let exact = request.matchRange.clipped(toUTF16Length: request.storage.length)
        let lineEnd = NSMaxRange(lineRange)
        let enclosing: NSRange = if exact.length > 0 {
            NSRange(
                location: max(composedSequences.range(containing: exact.location).location, lineRange.location),
                length: max(0, min(
                    NSMaxRange(composedSequences.range(containing: exact.location + exact.length - 1)), lineEnd
                ) - max(composedSequences.range(containing: exact.location).location, lineRange.location))
            )
        } else {
            exact
        }

        let cap = TextSearchEngine.maximumPreviewContextUTF16PerSide
        let exactEnd = NSMaxRange(exact)
        let enclosedLeft = exact.location - enclosing.location
        let enclosedRight = NSMaxRange(enclosing) - exactEnd
        let left = expandBackward(
            from: enclosedLeft <= cap ? enclosing.location : exact.location,
            to: lineRange.location,
            graphemes: request.contextGraphemes,
            budget: cap - min(enclosedLeft, cap),
            cache: &composedSequences
        )
        let right = expandForward(
            from: enclosedRight <= cap ? NSMaxRange(enclosing) : exactEnd,
            to: lineEnd,
            graphemes: request.contextGraphemes,
            budget: cap - min(enclosedRight, cap),
            cache: &composedSequences
        )

        let coreRange = NSRange(location: left, length: right - left)
        request.instrumentation?.recordPreviewCopy(length: coreRange.length)
        let leading = left > lineRange.location ? TextSearchEngine.previewEllipsis : ""
        let trailing = right < lineEnd ? TextSearchEngine.previewEllipsis : ""
        let preview = leading + request.storage.substring(with: coreRange) + trailing
        return TextSearchPreviewSnippet(
            preview: preview,
            matchRange: NSRange(location: (leading as NSString).length + exact.location - left, length: exact.length)
        )
    }

    private static func expandBackward(
        from start: Int, to limit: Int, graphemes: Int, budget: Int,
        cache: inout TextSearchComposedSequenceCache
    ) -> Int {
        var cursor = start
        var remG = graphemes
        var remU = budget
        while remG > 0, remU > 0, cursor > limit {
            let prev = cache.range(containing: cursor - 1)
            let step = cursor - prev.location
            guard prev.location >= limit, step <= remU else { break }
            cursor = prev.location
            remG -= 1
            remU -= step
        }
        return cursor
    }

    private static func expandForward(
        from start: Int, to limit: Int, graphemes: Int, budget: Int,
        cache: inout TextSearchComposedSequenceCache
    ) -> Int {
        var cursor = start
        var remG = graphemes
        var remU = budget
        while remG > 0, remU > 0, cursor < limit {
            let nextEnd = NSMaxRange(cache.range(containing: cursor))
            let step = nextEnd - cursor
            guard nextEnd <= limit, step <= remU else { break }
            cursor = nextEnd
            remG -= 1
            remU -= step
        }
        return cursor
    }
}
