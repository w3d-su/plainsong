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
        let open = after == .other || (after == .punctuation && before != .other) || unitAfter
            .map(Self.isAttention) == true
        let close = before == .other || (before == .punctuation && after != .other) || unitBefore
            .map(Self.isAttention) == true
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

    private static func isAttention(_ unit: UInt16) -> Bool {
        unit == MarkdownUnit.asterisk || unit == MarkdownUnit.underscore || unit == MarkdownUnit.tilde
    }
}

enum MarkdownCharacterGroup: Equatable {
    case whitespace, punctuation, other

    init(startingAt index: Int, in text: [UInt16]) {
        guard index < text.count else { self = .whitespace; return }
        let unit = text[index]
        if UTF16.isLeadSurrogate(unit), index + 1 < text.count, UTF16.isTrailSurrogate(text[index + 1]) {
            self.init(Unicode.Scalar(0x10000 + (UInt32(unit - 0xD800) << 10) + UInt32(text[index + 1] - 0xDC00)))
        } else {
            self.init(Unicode.Scalar(unit))
        }
    }

    init(endingAt index: Int, in text: [UInt16]) {
        guard index > 0 else { self = .whitespace; return }
        let unit = text[index - 1]
        if UTF16.isTrailSurrogate(unit), index > 1, UTF16.isLeadSurrogate(text[index - 2]) {
            self.init(Unicode.Scalar(0x10000 + (UInt32(text[index - 2] - 0xD800) << 10) + UInt32(unit - 0xDC00)))
        } else {
            self.init(Unicode.Scalar(unit))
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
                        for mid in members[(openerSlot + 1) ..< closerSlot] {
                            isActive[mid] = false
                        }
                    }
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
                else {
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

/// Zero-regex CommonMark §6.5 URI and email autolink check directly over UTF-16 code units.
enum MarkdownAutolinkMatcher {
    static func isAutolink(_ slice: ArraySlice<UInt16>) -> Bool {
        guard let first = slice.first else { return false }
        if MarkdownUnit.isASCIILetter(first), hasAutolinkScheme(slice) { return true }
        return isEmailAutolink(slice)
    }

    private static func hasAutolinkScheme(_ slice: ArraySlice<UInt16>) -> Bool {
        var idx = slice.index(after: slice.startIndex)
        var schemeRest = 0
        while idx < slice.endIndex, schemeRest <= 31 {
            let unit = slice[idx]
            if unit == MarkdownUnit.colon { return schemeRest >= 1 }
            guard isASCIIAlnum(unit) || unit == MarkdownUnit.plus || unit == MarkdownUnit.dot
                || unit == MarkdownUnit.dash else { return false }
            schemeRest += 1
            idx = slice.index(after: idx)
        }
        return false
    }

    private static func isEmailAutolink(_ slice: ArraySlice<UInt16>) -> Bool {
        guard let atIdx = slice.firstIndex(of: 0x40), atIdx > slice.startIndex else { return false }
        let afterAt = slice.index(after: atIdx)
        guard afterAt < slice.endIndex, !slice[afterAt...].contains(0x40),
              slice[..<atIdx].allSatisfy(isEmailLocalUnit) else { return false }
        var labelStart = afterAt
        while true {
            let dot = slice[labelStart...].firstIndex(of: MarkdownUnit.dot) ?? slice.endIndex
            let len = dot - labelStart
            guard (1 ... 63).contains(len), isASCIIAlnum(slice[labelStart]), isASCIIAlnum(slice[dot - 1]),
                  slice[labelStart ..< dot].allSatisfy({ isASCIIAlnum($0) || $0 == MarkdownUnit.dash })
            else { return false }
            if dot == slice.endIndex { return true }
            labelStart = dot + 1
        }
    }

    private static func isEmailLocalUnit(_ unit: UInt16) -> Bool {
        isASCIIAlnum(unit) || unit == 0x2E || unit == 0x21 || (0x23 ... 0x27).contains(unit) || unit == 0x2A
            || unit == 0x2B || unit == 0x2D || unit == 0x2F || unit == 0x3D || unit == 0x3F
            || (0x5E ... 0x60).contains(unit) || (0x7B ... 0x7E).contains(unit)
    }

    private static func isASCIIAlnum(_ unit: UInt16) -> Bool {
        MarkdownUnit.isASCIILetter(unit) || MarkdownUnit.isASCIIDigit(unit)
    }
}
