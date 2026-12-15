import Foundation

/// A run of `*`, `_` or `~` in a paragraph's text, classified as micromark's attention
/// and GFM strikethrough tokenizers classify it.
struct MarkdownDelimiterRun: Equatable {
    let position: Int
    let marker: UInt16
    let length: Int
    let canOpen: Bool
    let canClose: Bool

    /// `nil` for a run of three or more `~`, which is not strikethrough.
    init?(in text: [UInt16], from start: Int, to end: Int) {
        let marker = text[start]
        guard marker != MarkdownUnit.tilde || end - start <= 2 else { return nil }
        let before = MarkdownCharacterGroup(endingAt: start, in: text)
        let after = MarkdownCharacterGroup(startingAt: end, in: text)
        let unitBefore = start > 0 ? text[start - 1] : nil
        let unitAfter = end < text.count ? text[end] : nil
        // micromark: an adjacent attention marker also allows opening or closing.
        let open = after == .other || after == .punctuation && before != .other
            || unitAfter.map(Self.isAttentionMarker) == true
        let close = before == .other || before == .punctuation && after != .other
            || unitBefore.map(Self.isAttentionMarker) == true
        position = start
        self.marker = marker
        length = end - start
        if marker == MarkdownUnit.underscore {
            canOpen = open && (before != .other || !close)
            canClose = close && (after != .other || !open)
        } else {
            canOpen = open
            canClose = close
        }
    }

    private static func isAttentionMarker(_ unit: UInt16) -> Bool {
        unit == MarkdownUnit.asterisk || unit == MarkdownUnit.underscore || unit == MarkdownUnit.tilde
    }
}

/// CommonMark's character classes for flanking: whitespace (line endings and the text's
/// edges included), Unicode punctuation and symbols (P and S), and everything else.
enum MarkdownCharacterGroup: Equatable {
    case whitespace
    case punctuation
    case other

    init(startingAt index: Int, in text: [UInt16]) {
        guard index < text.count else {
            self = .whitespace
            return
        }
        let unit = text[index]
        if UTF16.isLeadSurrogate(unit), index + 1 < text.count, UTF16.isTrailSurrogate(text[index + 1]) {
            self.init(Self.scalar(lead: unit, trail: text[index + 1]))
        } else {
            self.init(Unicode.Scalar(unit))
        }
    }

    init(endingAt index: Int, in text: [UInt16]) {
        guard index > 0 else {
            self = .whitespace
            return
        }
        let unit = text[index - 1]
        if UTF16.isTrailSurrogate(unit), index > 1, UTF16.isLeadSurrogate(text[index - 2]) {
            self.init(Self.scalar(lead: text[index - 2], trail: unit))
        } else {
            self.init(Unicode.Scalar(unit))
        }
    }

    private static func scalar(lead: UInt16, trail: UInt16) -> Unicode.Scalar? {
        Unicode.Scalar(0x10000 + (UInt32(lead - 0xD800) << 10) + UInt32(trail - 0xDC00))
    }

    init(_ scalar: Unicode.Scalar?) {
        guard let scalar else {
            self = .other
            return
        }
        switch scalar.value {
        case 0x09, 0x0A, 0x0C, 0x0D:
            self = .whitespace
            return
        default:
            break
        }
        switch scalar.properties.generalCategory {
        case .spaceSeparator:
            self = .whitespace
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            self = .punctuation
        default:
            self = .other
        }
    }
}

/// Pairs delimiter runs into emphasis, strong emphasis and strikethrough spans, as
/// micromark resolves them, so the paragraph conversion can leave a line ending inside
/// such a span alone.
///
/// Inline links resolve their text independently in both passes. Other bracket
/// pairs may be references to definitions elsewhere. Also protect spans found
/// when all those pairs resolve, keeping nested pairs in closing order.
enum MarkdownEmphasisMatcher {
    /// Above this many runs in one paragraph the matcher gives up (`nil`), and the
    /// caller treats every line ending as inside a span.
    static let maximumRuns = 1000

    static func matchedSpans(
        runs: [MarkdownDelimiterRun],
        inlineLinkTexts: [Range<Int>],
        bracketPairs: [Range<Int>]
    ) -> [Range<Int>]? {
        guard runs.count <= maximumRuns else { return nil }
        let confirmed = spans(of: runs, linkTexts: inlineLinkTexts)
        guard inlineLinkTexts.count < bracketPairs.count else { return confirmed }
        return confirmed + spans(of: runs, linkTexts: bracketPairs)
    }

    private static func spans(of runs: [MarkdownDelimiterRun], linkTexts: [Range<Int>]) -> [Range<Int>] {
        var state = MatchState(runs: runs)
        for linkText in linkTexts {
            let lower = runs.partitioningIndex { $0.position > linkText.lowerBound }
            let upper = runs.partitioningIndex { $0.position >= linkText.upperBound }
            let members = (lower ..< max(lower, upper)).filter { state.isActive[$0] }
            state.resolve(members)
            for member in members {
                state.isActive[member] = false
            }
        }
        state.resolve(runs.indices.filter { state.isActive[$0] })
        return state.spans
    }

    private struct MatchState {
        let runs: [MarkdownDelimiterRun]
        var remaining: [Int]
        var isActive: [Bool]
        var spans: [Range<Int>] = []

        init(runs: [MarkdownDelimiterRun]) {
            self.runs = runs
            remaining = runs.map(\.length)
            isActive = Array(repeating: true, count: runs.count)
        }

        /// Emphasis first, removing the runs inside each span as CommonMark does, then
        /// strikethrough over the runs left, which micromark resolves after emphasis.
        mutating func resolve(_ members: [Int]) {
            resolve(members, markers: [MarkdownUnit.asterisk, MarkdownUnit.underscore])
            resolve(members.filter { isActive[$0] }, markers: [MarkdownUnit.tilde])
        }

        private mutating func resolve(_ members: [Int], markers: Set<UInt16>) {
            for (closerSlot, closer) in members.enumerated()
                where markers.contains(runs[closer].marker) && runs[closer].canClose
            {
                while isActive[closer], remaining[closer] > 0,
                      let openerSlot = opener(for: closer, in: members[..<closerSlot])
                {
                    match(
                        opener: members[openerSlot],
                        closer: closer,
                        between: members[(openerSlot + 1) ..< closerSlot]
                    )
                }
            }
        }

        private func opener(for closer: Int, in candidates: ArraySlice<Int>) -> Int? {
            let closing = runs[closer]
            for slot in candidates.indices.reversed() {
                let candidate = candidates[slot]
                let opening = runs[candidate]
                guard isActive[candidate], remaining[candidate] > 0, opening.canOpen,
                      opening.marker == closing.marker
                else { continue }
                if closing.marker == MarkdownUnit.tilde {
                    if remaining[candidate] == remaining[closer] { return slot }
                    continue
                }
                // CommonMark's rule of three, on the sizes left, as micromark applies it.
                let sizes = remaining[candidate] + remaining[closer]
                if opening.canClose || closing.canOpen, remaining[closer] % 3 != 0, sizes % 3 == 0 {
                    continue
                }
                return slot
            }
            return nil
        }

        private mutating func match(opener: Int, closer: Int, between: ArraySlice<Int>) {
            let used = if runs[closer].marker == MarkdownUnit.tilde {
                remaining[closer]
            } else {
                remaining[opener] > 1 && remaining[closer] > 1 ? 2 : 1
            }
            remaining[opener] -= used
            remaining[closer] -= used
            spans.append(runs[opener].position ..< runs[closer].position + runs[closer].length)
            if runs[closer].marker != MarkdownUnit.tilde {
                for member in between {
                    isActive[member] = false
                }
            }
        }
    }
}

private extension Array {
    /// The first index whose element satisfies `predicate`, for a predicate that is
    /// false and then true along the array.
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }
}
