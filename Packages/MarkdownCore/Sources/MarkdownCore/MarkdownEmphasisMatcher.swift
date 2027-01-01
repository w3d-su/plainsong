import Foundation

/// A run of `*`, `_` or `~` in a paragraph's text, classified as micromark's attention
/// and GFM strikethrough tokenizers classify it.
struct MarkdownDelimiterRun: Equatable {
    let position: Int, marker: UInt16, length: Int, canOpen: Bool, canClose: Bool

    /// `nil` for a run of three or more `~`, which is not strikethrough.
    init?(in text: [UInt16], from start: Int, to end: Int) {
        let marker = text[start]
        guard marker != 0x7E || end - start <= 2 else { return nil }
        let before = MarkdownCharacterGroup(in: text, at: start, backward: true)
        let after = MarkdownCharacterGroup(in: text, at: end, backward: false)
        let isAtt: (UInt16) -> Bool = { $0 == 0x2A || $0 == 0x5F || $0 == 0x7E }
        let open = after == .other || (after == .punctuation && before != .other) ||
            (end < text.count && isAtt(text[end]))
        let close = before == .other || (before == .punctuation && after != .other) ||
            (start > 0 && isAtt(text[start - 1]))
        position = start
        self.marker = marker
        length = end - start
        canOpen = marker == 0x5F ? open && (before != .other || !close) : open
        canClose = marker == 0x5F ? close && (after != .other || !open) : close
    }
}

/// CommonMark's character classes for flanking: whitespace (line endings and the text's
/// edges included), Unicode punctuation and symbols (P and S), and everything else.
enum MarkdownCharacterGroup: Equatable {
    case whitespace, punctuation, other

    init(in text: [UInt16], at index: Int, backward: Bool) {
        guard backward ? index > 0 : index < text.count else {
            self = .whitespace
            return
        }
        let unit = text[backward ? index - 1 : index]
        let scalar: Unicode.Scalar? = if backward, UTF16.isTrailSurrogate(unit), index > 1,
                                         UTF16.isLeadSurrogate(text[index - 2])
        {
            Unicode.Scalar(0x10000 + (UInt32(text[index - 2] - 0xD800) << 10) + UInt32(unit - 0xDC00))
        } else if !backward, UTF16.isLeadSurrogate(unit), index + 1 < text.count,
                  UTF16.isTrailSurrogate(text[index + 1])
        {
            Unicode.Scalar(0x10000 + (UInt32(unit - 0xD800) << 10) + UInt32(text[index + 1] - 0xDC00))
        } else { Unicode.Scalar(unit) }
        guard let scalar else {
            self = .other
            return
        }
        if [0x09, 0x0A, 0x0C, 0x0D].contains(scalar.value) {
            self = .whitespace
            return
        }
        switch scalar.properties.generalCategory {
        case .spaceSeparator: self = .whitespace
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: self = .punctuation
        default: self = .other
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
        runs: [MarkdownDelimiterRun], inlineLinkTexts: [Range<Int>], bracketPairs: [Range<Int>]
    ) -> [Range<Int>]? {
        guard runs.count <= maximumRuns else { return nil }
        let confirmed = spans(of: runs, linkTexts: inlineLinkTexts)
        return inlineLinkTexts.count < bracketPairs.count
            ? confirmed + spans(of: runs, linkTexts: bracketPairs)
            : confirmed
    }

    private static func spans(of runs: [MarkdownDelimiterRun], linkTexts: [Range<Int>]) -> [Range<Int>] {
        var remaining = runs.map(\.length), active = Array(repeating: true, count: runs.count), out: [Range<Int>] = []
        func resolve(_ members: [Int], tilde: Bool) {
            for (slot, closer) in members.enumerated()
                where runs[closer].canClose && (runs[closer].marker == 0x7E) == tilde
            {
                while active[closer], remaining[closer] > 0,
                      let opSlot = findOpener(
                          for: closer,
                          in: members[..<slot],
                          runs: runs,
                          rem: remaining,
                          active: active
                      )
                {
                    let op = members[opSlot]
                    let used = tilde ? remaining[closer] : (remaining[op] > 1 && remaining[closer] > 1 ? 2 : 1)
                    remaining[op] -= used
                    remaining[closer] -= used
                    out.append(runs[op].position ..< runs[closer].position + runs[closer].length)
                    if !tilde { for mid in members[(opSlot + 1) ..< slot] {
                        active[mid] = false
                    } }
                }
            }
        }
        for link in linkTexts {
            let low = runs.lowerBound { $0.position > link.lowerBound },
                high = runs.lowerBound { $0.position >= link.upperBound }
            let members = (low ..< max(low, high)).filter { active[$0] }
            resolve(members, tilde: false)
            resolve(members.filter { active[$0] }, tilde: true)
            for idx in members {
                active[idx] = false
            }
        }
        let rest = runs.indices.filter { active[$0] }
        resolve(rest, tilde: false)
        resolve(rest.filter { active[$0] }, tilde: true)
        return out
    }

    private static func findOpener(
        for closer: Int, in candidates: ArraySlice<Int>, runs: [MarkdownDelimiterRun], rem: [Int], active: [Bool]
    ) -> Int? {
        let closing = runs[closer]
        for slot in candidates.indices.reversed() {
            let cand = candidates[slot], opening = runs[cand]
            guard active[cand], rem[cand] > 0, opening.canOpen, opening.marker == closing.marker else { continue }
            if closing.marker == 0x7E {
                if rem[cand] == rem[closer] { return slot }
                continue
            }
            if opening.canClose || closing.canOpen, rem[closer] % 3 != 0,
               (rem[cand] + rem[closer]) % 3 == 0 { continue }
            return slot
        }
        return nil
    }
}

/// Zero-regex CommonMark §6.5 URI and email autolink check directly over UTF-16 code units.
enum MarkdownAutolinkMatcher {
    static func isAutolink(_ slice: ArraySlice<UInt16>) -> Bool {
        guard let first = slice.first else { return false }
        if first.isASCIILetter, let colon = slice.dropFirst().prefix(32).firstIndex(of: 0x3A),
           colon > slice.index(after: slice.startIndex),
           slice[slice.index(after: slice.startIndex) ..< colon].allSatisfy({
               $0.isASCIILetter || $0.isASCIIDigit || $0 == 0x2B || $0 == 0x2E || $0 == 0x2D
           }) { return true }
        guard let atIdx = slice.firstIndex(of: 0x40), atIdx > slice.startIndex else { return false }
        let afterAt = slice.index(after: atIdx)
        guard afterAt < slice.endIndex, !slice[afterAt...].contains(0x40),
              slice[..<atIdx].allSatisfy({
                  $0.isASCIILetter || $0.isASCIIDigit || $0 == 0x2E || $0 == 0x21 || (0x23 ... 0x27).contains($0)
                      || $0 == 0x2A || $0 == 0x2B || $0 == 0x2D || $0 == 0x2F || $0 == 0x3D || $0 == 0x3F
                      || (0x5E ... 0x60).contains($0) || (0x7B ... 0x7E).contains($0)
              }) else { return false }
        return slice[afterAt...].split(separator: 0x2E, omittingEmptySubsequences: false).allSatisfy { label in
            (1 ... 63).contains(label.count) && (label.first!.isASCIILetter || label.first!.isASCIIDigit)
                && (label.last!.isASCIILetter || label.last!.isASCIIDigit)
                && label.allSatisfy { $0.isASCIILetter || $0.isASCIIDigit || $0 == 0x2D }
        }
    }
}
