import Foundation

struct MarkdownDelimiterRun: Equatable {
    let position: Int
    let marker: UInt16
    let length: Int
    let canOpen: Bool
    let canClose: Bool

    init?(in text: [UInt16], from start: Int, to end: Int) {
        let marker = text[start]
        guard marker != MarkdownUnit.tilde || end - start <= 2 else { return nil }
        let before = MarkdownCharacterGroup(endingAt: start, in: text)
        let after = MarkdownCharacterGroup(startingAt: end, in: text)
        let unitBefore = start > 0 ? text[start - 1] : nil
        let unitAfter = end < text.count ? text[end] : nil
        let open = after == .other || (after == .punctuation && before != .other) || unitAfter.map(Self.isAttention) == true
        let close = before == .other || (before == .punctuation && after != .other) || unitBefore.map(Self.isAttention) == true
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

    private static func isAttention(_ u: UInt16) -> Bool {
        u == MarkdownUnit.asterisk || u == MarkdownUnit.underscore || u == MarkdownUnit.tilde
    }
}

enum MarkdownCharacterGroup: Equatable {
    case whitespace, punctuation, other

    init(startingAt index: Int, in text: [UInt16]) {
        guard index < text.count else { self = .whitespace; return }
        let u = text[index]
        if UTF16.isLeadSurrogate(u), index + 1 < text.count, UTF16.isTrailSurrogate(text[index + 1]) {
            self.init(Unicode.Scalar(0x10000 + (UInt32(u - 0xD800) << 10) + UInt32(text[index + 1] - 0xDC00)))
        } else {
            self.init(Unicode.Scalar(u))
        }
    }

    init(endingAt index: Int, in text: [UInt16]) {
        guard index > 0 else { self = .whitespace; return }
        let u = text[index - 1]
        if UTF16.isTrailSurrogate(u), index > 1, UTF16.isLeadSurrogate(text[index - 2]) {
            self.init(Unicode.Scalar(0x10000 + (UInt32(text[index - 2] - 0xD800) << 10) + UInt32(u - 0xDC00)))
        } else {
            self.init(Unicode.Scalar(u))
        }
    }

    init(_ scalar: Unicode.Scalar?) {
        guard let scalar else { self = .other; return }
        if scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0C || scalar.value == 0x0D {
            self = .whitespace; return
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

enum MarkdownEmphasisMatcher {
    static let maximumRuns = 1000

    static func matchedSpans(
        runs: [MarkdownDelimiterRun], inlineLinkTexts: [Range<Int>], bracketPairs: [Range<Int>]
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
            for member in members { state.isActive[member] = false }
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

        mutating func resolve(_ members: [Int]) {
            resolve(members, tildeOnly: false)
            resolve(members.filter { isActive[$0] }, tildeOnly: true)
        }

        private mutating func resolve(_ members: [Int], tildeOnly: Bool) {
            for (closerSlot, closer) in members.enumerated() where runs[closer].canClose {
                let isTilde = runs[closer].marker == MarkdownUnit.tilde
                guard isTilde == tildeOnly else { continue }
                while isActive[closer], remaining[closer] > 0,
                      let openerSlot = opener(for: closer, in: members[..<closerSlot])
                {
                    let op = members[openerSlot]
                    let used = isTilde ? remaining[closer] : (remaining[op] > 1 && remaining[closer] > 1 ? 2 : 1)
                    remaining[op] -= used
                    remaining[closer] -= used
                    spans.append(runs[op].position ..< runs[closer].position + runs[closer].length)
                    if !isTilde {
                        for mid in members[(openerSlot + 1) ..< closerSlot] { isActive[mid] = false }
                    }
                }
            }
        }

        private func opener(for closer: Int, in candidates: ArraySlice<Int>) -> Int? {
            let closing = runs[closer]
            for slot in candidates.indices.reversed() {
                let candidate = candidates[slot]
                let opening = runs[candidate]
                guard isActive[candidate], remaining[candidate] > 0, opening.canOpen, opening.marker == closing.marker else {
                    continue
                }
                if closing.marker == MarkdownUnit.tilde {
                    if remaining[candidate] == remaining[closer] { return slot }
                    continue
                }
                if opening.canClose || closing.canOpen, remaining[closer] % 3 != 0,
                   (remaining[candidate] + remaining[closer]) % 3 == 0 { continue }
                return slot
            }
            return nil
        }
    }
}

private extension Array {
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0; var high = count
        while low < high {
            let mid = (low + high) / 2
            if predicate(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
