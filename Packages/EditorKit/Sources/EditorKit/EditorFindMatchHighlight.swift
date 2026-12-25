import AppKit
import Foundation

/// Find-match highlight requested by App for the focused editor (presentation only).
public struct EditorFindMatchHighlightRequest: Equatable, Sendable {
    public let generation: UInt64
    public let matches: [NSRange]
    public let currentIndex: Int?

    public init(generation: UInt64, matches: [NSRange], currentIndex: Int?) {
        self.generation = generation
        self.matches = matches
        self.currentIndex = currentIndex
    }

    public static let none = EditorFindMatchHighlightRequest(generation: 0, matches: [], currentIndex: nil)
}

/// Marker carried by backing ranges that currently show a find-match highlight.
/// Keeps NSObject identity equality so adjacent matches preserve per-match boundaries.
final class EditorFindMatchHighlightMarker: NSObject {
    static let attribute = NSAttributedString.Key("app.plainsong.editorFind.matchHighlight")
    static let coveredBackgroundAttribute = NSAttributedString.Key("app.plainsong.editorFind.coveredBackground")

    enum Role: Equatable { case current, other }

    let role: Role
    let generation: UInt64

    init(role: Role, generation: UInt64) {
        self.role = role
        self.generation = generation
    }
}

/// Applies, clears, and preserves find-match decoration on a text storage.
@MainActor
enum EditorFindMatchHighlight {
    typealias CoveredBackground = (range: NSRange, color: NSColor)

    struct PreviousHighlightState {
        let request: EditorFindMatchHighlightRequest?
        let decoratedSpan: NSRange?
        let materialisation: NSRange?
    }

    static let visibleRangePadding = 2000

    static func backgroundColor(for role: EditorFindMatchHighlightMarker.Role) -> NSColor {
        switch role {
        case .current: .findHighlightColor
        case .other: .unemphasizedSelectedTextBackgroundColor
        }
    }

    @discardableResult
    static func apply(
        _ request: EditorFindMatchHighlightRequest?,
        visibleRange: NSRange?,
        previouslyDecorated: NSRange?,
        to textStorage: NSTextStorage
    ) -> NSRange? {
        apply(
            request,
            previous: PreviousHighlightState(request: nil, decoratedSpan: previouslyDecorated, materialisation: nil),
            visibleRange: visibleRange,
            to: textStorage
        )
    }

    /// Replaces find decoration with `request`, binary-searching sorted matches in the padded
    /// viewport and using an O(1) 2-range fast path when `⌘G` steps only `currentIndex`.
    @discardableResult
    static func apply(
        _ request: EditorFindMatchHighlightRequest?,
        previous: PreviousHighlightState,
        visibleRange: NSRange?,
        to textStorage: NSTextStorage
    ) -> NSRange? {
        let length = textStorage.length
        let materialisation = materialisationRange(for: visibleRange, storageLength: length)

        if let request,
           let previousRequest = previous.request,
           let previousMaterialisation = previous.materialisation,
           previousMaterialisation == materialisation,
           previousRequest.generation == request.generation,
           previousRequest.matches == request.matches,
           previous.decoratedSpan != nil
        {
            return updateCurrentMatchOnly(
                request: request,
                previousIndex: previousRequest.currentIndex,
                materialisation: materialisation,
                previouslyDecorated: previous.decoratedSpan,
                in: textStorage
            )
        }

        textStorage.beginEditing()
        defer { textStorage.endEditing() }
        let clearRanges = [previous.decoratedSpan, materialisation].compactMap { $0 }
        clear(in: textStorage, searching: clearRanges)

        guard let request, !request.matches.isEmpty, materialisation.length > 0 else { return nil }
        let startIndex = firstCandidateIndex(in: request.matches, windowStart: materialisation.location)
        let windowEnd = NSMaxRange(materialisation)
        var decorated: NSRange?

        for index in startIndex ..< request.matches.count {
            let match = request.matches[index]
            if request.matches.count > 32, match.location >= windowEnd { break }
            guard isValidMatch(match, inLength: length),
                  NSIntersectionRange(match, materialisation).length > 0
            else { continue }
            let role: EditorFindMatchHighlightMarker.Role = index == request.currentIndex ? .current : .other
            decorate(range: match, role: role, generation: request.generation, in: textStorage)
            decorated = decorated.map { NSUnionRange($0, match) } ?? match
        }
        return decorated
    }

    static func materialisationRange(for visibleRange: NSRange?, storageLength: Int) -> NSRange {
        let safeLength = max(0, storageLength)
        let whole = NSRange(location: 0, length: safeLength)
        guard let visibleRange, visibleRange.location != NSNotFound else { return whole }
        guard visibleRange.location >= 0, visibleRange.location <= safeLength, visibleRange.length >= 0 else {
            return NSRange(location: 0, length: 0)
        }
        let visibleStart = visibleRange.location
        let visibleLength = min(visibleRange.length, safeLength - visibleStart)
        let start = visibleStart - min(visibleStart, visibleRangePadding)
        let visibleEnd = visibleStart + visibleLength
        let end = visibleEnd + min(safeLength - visibleEnd, visibleRangePadding)
        return end > start ? NSRange(location: start, length: end - start) : NSRange(location: 0, length: 0)
    }

    static func range(_ outer: NSRange, contains inner: NSRange) -> Bool {
        guard outer.location >= 0, outer.length >= 0, inner.location >= outer.location, inner.length >= 0 else {
            return false
        }
        let offset = inner.location - outer.location
        return offset <= outer.length && inner.length <= outer.length - offset
    }

    static func range(
        _ tracked: NSRange, afterEditing editedRange: NSRange, changeInLength: Int, storageLength: Int
    ) -> NSRange? {
        guard tracked.location >= 0, tracked.length >= 0, editedRange.location >= 0, editedRange.length >= 0 else {
            return nil
        }
        let (trackedEnd, endOverflow) = tracked.location.addingReportingOverflow(tracked.length)
        let (postEditEnd, postOverflow) = editedRange.location.addingReportingOverflow(editedRange.length)
        let (replacedLength, repLenOverflow) = editedRange.length.subtractingReportingOverflow(changeInLength)
        guard !endOverflow, !postOverflow, !repLenOverflow, replacedLength >= 0 else { return nil }
        let (replacedEnd, repEndOverflow) = editedRange.location.addingReportingOverflow(replacedLength)
        guard !repEndOverflow else { return nil }

        let transformed: NSRange
        if replacedEnd < tracked.location || (replacedEnd == tracked.location && replacedLength > 0) {
            let (shiftedLoc, locOverflow) = tracked.location.addingReportingOverflow(changeInLength)
            guard !locOverflow else { return nil }
            transformed = NSRange(location: shiftedLoc, length: tracked.length)
        } else if editedRange.location > trackedEnd || (editedRange.location == trackedEnd && replacedLength > 0) {
            transformed = tracked
        } else {
            let lower = min(tracked.location, editedRange.location)
            let (shiftedEnd, shiftOverflow) = trackedEnd.addingReportingOverflow(changeInLength)
            guard !shiftOverflow else { return nil }
            let upper = max(postEditEnd, shiftedEnd)
            guard upper >= lower else { return nil }
            transformed = NSRange(location: lower, length: upper - lower)
        }
        let clamped = transformed.clamped(toLength: max(0, storageLength))
        return clamped.length > 0 ? clamped : nil
    }

    static func clear(in textStorage: NSTextStorage, searching searchRange: NSRange? = nil) {
        clear(in: textStorage, searching: [searchRange ?? NSRange(location: 0, length: textStorage.length)])
    }

    @discardableResult
    static func clear(in textStorage: NSTextStorage, searching searchRanges: [NSRange]) -> Int {
        let bounds = mergedSearchBounds(searchRanges, storageLength: textStorage.length)
        guard !bounds.isEmpty else { return 0 }
        let decorated = decoratedRanges(in: textStorage, searching: bounds)
        let covered = coveredBackgrounds(in: textStorage, ranges: decorated)
        removeDecoration(in: textStorage, ranges: decorated, searchBounds: bounds)
        restore(covered, in: textStorage)
        return bounds.reduce(0) { $0 + $1.length }
    }

    static func collect(
        in textStorage: NSTextStorage, range: NSRange
    ) -> [(range: NSRange, marker: EditorFindMatchHighlightMarker)] {
        var preserved: [(range: NSRange, marker: EditorFindMatchHighlightMarker)] = []
        guard range.length > 0 else { return preserved }
        textStorage.enumerateAttribute(EditorFindMatchHighlightMarker.attribute, in: range) { value, attrRange, _ in
            if let marker = value as? EditorFindMatchHighlightMarker { preserved.append((attrRange, marker)) }
        }
        return preserved
    }

    static func restore(
        _ markers: [(range: NSRange, marker: EditorFindMatchHighlightMarker)], in textStorage: NSTextStorage
    ) {
        for preserved in markers {
            let clamped = preserved.range.clamped(toLength: textStorage.length)
            guard clamped.length > 0 else { continue }
            decorate(
                range: clamped,
                role: preserved.marker.role,
                generation: preserved.marker.generation,
                in: textStorage
            )
        }
    }

    static func mergedSearchBounds(_ ranges: [NSRange], storageLength: Int) -> [NSRange] {
        let sorted = ranges.map { $0.clamped(toLength: storageLength) }.filter { $0.length > 0 }
            .sorted { $0.location < $1.location }
        var merged: [NSRange] = []
        for candidate in sorted {
            if let last = merged.last, last.location + last.length >= candidate.location {
                merged[merged.count - 1] = NSUnionRange(last, candidate)
            } else {
                merged.append(candidate)
            }
        }
        return merged
    }
}

private extension EditorFindMatchHighlight {
    static func updateCurrentMatchOnly(
        request: EditorFindMatchHighlightRequest,
        previousIndex: Int?,
        materialisation: NSRange,
        previouslyDecorated: NSRange?,
        in textStorage: NSTextStorage
    ) -> NSRange? {
        guard previousIndex != request.currentIndex else { return previouslyDecorated }
        let length = textStorage.length
        let oldMatch = previousIndex.flatMap { request.matches.indices.contains($0) ? request.matches[$0] : nil }
        let newMatch = request.currentIndex.flatMap { request.matches.indices.contains($0) ? request.matches[$0] : nil }
        let targets: [(NSRange, EditorFindMatchHighlightMarker.Role)] = [
            oldMatch.map { ($0, .other) },
            newMatch.map { ($0, .current) },
        ].compactMap { $0 }
            .filter { isValidMatch($0.0, inLength: length) && NSIntersectionRange($0.0, materialisation).length > 0 }
        guard !targets.isEmpty else { return previouslyDecorated }
        textStorage.beginEditing()
        for (matchRange, role) in targets {
            clear(in: textStorage, searching: [matchRange])
            decorate(range: matchRange, role: role, generation: request.generation, in: textStorage)
        }
        textStorage.endEditing()
        return previouslyDecorated
    }

    private static func firstCandidateIndex(in matches: [NSRange], windowStart: Int) -> Int {
        guard matches.count > 32 else { return 0 }
        var low = 0, high = matches.count
        while low < high {
            let mid = low + (high - low) / 2
            let match = matches[mid]
            let (end, overflow) = match.location.addingReportingOverflow(max(0, match.length))
            if match.location >= 0, !overflow, end <= windowStart {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func isValidMatch(_ match: NSRange, inLength length: Int) -> Bool {
        match.length > 0 && match.location >= 0 && match.location <= length && length - match.location >= match.length
    }

    private static func decoratedRanges(in textStorage: NSTextStorage, searching bounds: [NSRange]) -> [NSRange] {
        var decorated: [NSRange] = []
        for bound in bounds {
            textStorage.enumerateAttribute(EditorFindMatchHighlightMarker.attribute, in: bound) { value, range, _ in
                if value is EditorFindMatchHighlightMarker { decorated.append(range) }
            }
        }
        return decorated
    }

    private static func coveredBackgrounds(in textStorage: NSTextStorage, ranges: [NSRange]) -> [CoveredBackground] {
        var covered: [CoveredBackground] = []
        for range in ranges {
            textStorage.enumerateAttribute(
                EditorFindMatchHighlightMarker.coveredBackgroundAttribute, in: range
            ) { value, range, _ in
                if let color = value as? NSColor { covered.append((range, color)) }
            }
        }
        return covered
    }

    private static func removeDecoration(in textStorage: NSTextStorage, ranges: [NSRange], searchBounds: [NSRange]) {
        for range in ranges {
            textStorage.removeAttribute(EditorFindMatchHighlightMarker.attribute, range: range)
            textStorage.removeAttribute(.backgroundColor, range: range)
        }
        var stranded: [NSRange] = []
        for bound in searchBounds {
            textStorage.enumerateAttribute(
                EditorFindMatchHighlightMarker.coveredBackgroundAttribute, in: bound
            ) { value, range, _ in
                if value != nil { stranded.append(range) }
            }
        }
        for range in stranded {
            textStorage.removeAttribute(EditorFindMatchHighlightMarker.coveredBackgroundAttribute, range: range)
        }
    }

    private static func restore(_ backgrounds: [CoveredBackground], in textStorage: NSTextStorage) {
        for covered in backgrounds {
            let clamped = covered.range.clamped(toLength: textStorage.length)
            if clamped.length > 0 { textStorage.addAttribute(.backgroundColor, value: covered.color, range: clamped) }
        }
    }

    private static func decorate(
        range: NSRange, role: EditorFindMatchHighlightMarker.Role, generation: UInt64, in textStorage: NSTextStorage
    ) {
        var covered: [CoveredBackground] = []
        textStorage.enumerateAttribute(.backgroundColor, in: range) { value, subrange, _ in
            if let color = value as? NSColor { covered.append((subrange, color)) }
        }
        textStorage.removeAttribute(EditorFindMatchHighlightMarker.coveredBackgroundAttribute, range: range)
        for item in covered {
            textStorage.addAttribute(
                EditorFindMatchHighlightMarker.coveredBackgroundAttribute, value: item.color, range: item.range
            )
        }
        textStorage.addAttribute(
            EditorFindMatchHighlightMarker.attribute,
            value: EditorFindMatchHighlightMarker(role: role, generation: generation),
            range: range
        )
        textStorage.addAttribute(.backgroundColor, value: backgroundColor(for: role), range: range)
    }
}
