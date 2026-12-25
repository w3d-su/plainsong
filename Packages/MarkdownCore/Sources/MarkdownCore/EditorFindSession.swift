import Foundation

public enum EditorFindLimits {
    public static let retainedMatchCeiling = 10000
    public static let engineMatchLimit = retainedMatchCeiling + 1
}

public enum EditorFindAnchorPreference: Sendable, Equatable {
    case next
    case previous
}

/// Pure in-document find session over `TextSearchEngine` results.
public struct EditorFindSession: Equatable, Sendable {
    public let query: TextSearchQuery
    public let matches: [TextSearchMatch]
    public let isTruncated: Bool
    public let currentOrdinal: Int?
    public let caretAnchorUTF16: Int

    public var total: Int {
        matches.count
    }

    public var currentMatch: TextSearchMatch? {
        guard let currentOrdinal, matches.indices.contains(currentOrdinal - 1) else { return nil }
        return matches[currentOrdinal - 1]
    }

    public init(
        engineResults: [TextSearchMatch],
        query: TextSearchQuery,
        caretAnchorUTF16: Int = 0,
        preferredOrdinal: Int? = nil
    ) {
        let ceiling = EditorFindLimits.retainedMatchCeiling
        let truncated = engineResults.count > ceiling
        self.init(
            retainedMatches: truncated ? Array(engineResults.prefix(ceiling)) : engineResults,
            isTruncated: truncated,
            query: query,
            caretAnchorUTF16: caretAnchorUTF16,
            preferredOrdinal: preferredOrdinal
        )
    }

    public static func search(
        in text: String,
        query: TextSearchQuery,
        caretAnchorUTF16: Int = 0,
        preferredOrdinal: Int? = nil
    ) -> Self {
        Self(
            engineResults: TextSearchEngine.matches(in: text, query: query, limit: EditorFindLimits.engineMatchLimit),
            query: query,
            caretAnchorUTF16: caretAnchorUTF16,
            preferredOrdinal: preferredOrdinal
        )
    }

    public static func empty(query: TextSearchQuery, caretAnchorUTF16: Int = 0) -> Self {
        Self(engineResults: [], query: query, caretAnchorUTF16: caretAnchorUTF16)
    }

    public func withCaretAnchor(_ caretAnchorUTF16: Int) -> Self {
        Self(retainedMatches: matches, isTruncated: isTruncated, query: query,
             caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: nil)
    }

    public func withUnresolvedCurrent(caretAnchorUTF16: Int) -> Self {
        Self(retainedMatches: matches, isTruncated: isTruncated, query: query,
             caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: nil, allowUnresolvedCurrent: true)
    }

    public func withCurrentOrdinal(_ ordinal: Int, caretAnchorUTF16: Int) -> Self {
        Self(retainedMatches: matches, isTruncated: isTruncated, query: query,
             caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: ordinal)
    }

    public func next() -> Self {
        stepped(by: 1)
    }

    public func previous() -> Self {
        stepped(by: -1)
    }

    public func stepped(by steps: Int) -> Self {
        guard !matches.isEmpty, steps != 0 else { return self }
        let total = matches.count
        let wrapped = steps % total
        let startIndex: Int
        let offset: Int
        if let currentOrdinal {
            startIndex = currentOrdinal - 1
            offset = wrapped
        } else {
            let preference: EditorFindAnchorPreference = steps > 0 ? .next : .previous
            let resolved = Self.ordinal(nearestTo: caretAnchorUTF16, preferring: preference, in: matches)
                ?? (steps > 0 ? 1 : total)
            startIndex = resolved - 1
            offset = wrapped - (steps > 0 ? 1 : -1)
        }
        var index = (startIndex + offset) % total
        if index < 0 { index += total }
        return Self(retainedMatches: matches, isTruncated: isTruncated, query: query,
                    caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: index + 1)
    }

    /// Binary-searches sorted `matches` in O(log M).
    public static func ordinal(
        nearestTo anchor: Int,
        preferring preference: EditorFindAnchorPreference,
        in matches: [TextSearchMatch]
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        let idx = lowerBound(forLocation: max(0, anchor), in: matches)
        return switch preference {
        case .next: idx < matches.count ? idx + 1 : 1
        case .previous: idx > 0 ? idx : matches.count
        }
    }

    static func lowerBound(forLocation target: Int, in matches: [TextSearchMatch]) -> Int {
        var low = 0
        var high = matches.count
        while low < high {
            let mid = low + (high - low) / 2
            if matches[mid].range.location < target { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private init(
        retainedMatches: [TextSearchMatch],
        isTruncated: Bool,
        query: TextSearchQuery,
        caretAnchorUTF16: Int,
        preferredOrdinal: Int?,
        allowUnresolvedCurrent: Bool = false
    ) {
        self.query = query
        matches = retainedMatches
        self.isTruncated = isTruncated
        self.caretAnchorUTF16 = max(0, caretAnchorUTF16)
        if retainedMatches.isEmpty || (allowUnresolvedCurrent && preferredOrdinal == nil) {
            currentOrdinal = nil
        } else if let preferredOrdinal, (1 ... retainedMatches.count).contains(preferredOrdinal) {
            currentOrdinal = preferredOrdinal
        } else {
            currentOrdinal = Self.ordinal(nearestTo: self.caretAnchorUTF16, preferring: .next, in: retainedMatches)
        }
    }
}
