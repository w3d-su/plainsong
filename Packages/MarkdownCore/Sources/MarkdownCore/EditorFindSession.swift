import Foundation

/// Fixed v1 bounds for in-document find (docs/editor-find-gates.md §5.1).
///
/// The engine is **always** called with `engineMatchLimit` (`retainedMatchCeiling + 1`).
/// Truncation is detected by an overflow hit, not by an implementer-chosen second probe.
public enum EditorFindLimits {
    public static let retainedMatchCeiling = 10000, engineMatchLimit = retainedMatchCeiling + 1
}

/// Preference when resolving a 1-based ordinal from a caret anchor.
public enum EditorFindAnchorPreference: Sendable, Equatable { case next, previous }

/// Pure in-document find session over `TextSearchEngine` results.
public struct EditorFindSession: Equatable, Sendable {
    public let query: TextSearchQuery, matches: [TextSearchMatch]
    public let isTruncated: Bool, currentOrdinal: Int?, caretAnchorUTF16: Int
    public var total: Int {
        matches.count
    }

    public var currentMatch: TextSearchMatch? {
        currentOrdinal.flatMap { matches.indices.contains($0 - 1) ? matches[$0 - 1] : nil }
    }

    public init(
        engineResults: [TextSearchMatch], query: TextSearchQuery,
        caretAnchorUTF16: Int = 0, preferredOrdinal: Int? = nil
    ) {
        let cap = EditorFindLimits.retainedMatchCeiling, truncated = engineResults.count > cap
        self.init(
            retainedMatches: truncated ? Array(engineResults.prefix(cap)) : engineResults,
            isTruncated: truncated, query: query, caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: preferredOrdinal
        )
    }

    public static func search(
        in text: String, query: TextSearchQuery, caretAnchorUTF16: Int = 0, preferredOrdinal: Int? = nil
    ) -> Self {
        search(
            in: text, query: query, caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: preferredOrdinal,
            isCancelled: { false }
        ) ?? .empty(query: query, caretAnchorUTF16: caretAnchorUTF16)
    }

    /// `nil` when `isCancelled` stopped the search. Matches have no preview.
    public static func search(
        in text: String, query: TextSearchQuery, caretAnchorUTF16: Int = 0, preferredOrdinal: Int? = nil,
        isCancelled: () -> Bool
    ) -> Self? {
        TextSearchEngine.rangeMatches(
            in: text, query: query, limit: EditorFindLimits.engineMatchLimit, isCancelled: isCancelled
        ).map {
            Self(
                engineResults: $0, query: query,
                caretAnchorUTF16: caretAnchorUTF16, preferredOrdinal: preferredOrdinal
            )
        }
    }

    /// Empty / invalid query state (no matches, not truncated).
    public static func empty(query: TextSearchQuery, caretAnchorUTF16: Int = 0) -> Self {
        Self(engineResults: [], query: query, caretAnchorUTF16: caretAnchorUTF16)
    }

    public func withCaretAnchor(_ caretAnchorUTF16: Int) -> Self {
        copy(caret: caretAnchorUTF16, ordinal: nil)
    }

    /// Matches remain, but there is no current hit (`0 / total` after Replace).
    ///
    /// Find search still resolves a nearest ordinal. Replace continuation must not
    /// wrap automatically when nothing starts at or after `resumeUTF16`.
    public func withUnresolvedCurrent(caretAnchorUTF16: Int) -> Self {
        copy(
            caret: caretAnchorUTF16,
            ordinal: nil,
            unresolved: true
        )
    }

    public func withCurrentOrdinal(_ ordinal: Int, caretAnchorUTF16: Int) -> Self {
        copy(
            caret: caretAnchorUTF16,
            ordinal: ordinal
        )
    }

    public func next() -> Self {
        stepped(by: 1)
    }

    public func previous() -> Self {
        stepped(by: -1)
    }

    /// Applies `steps` wrapped next/previous steps in one operation.
    ///
    /// Positive steps behave like repeated `next()`, negative like repeated `previous()`,
    /// including the first-step caret-anchor resolution when `currentOrdinal` is `nil`.
    /// Repeated ⌘G / ⇧⌘G pressed while a generation is still computing must not be
    /// compressed into a single step, so the controller accumulates a net count and
    /// applies it here without an O(steps) loop.
    public func stepped(by steps: Int) -> Self {
        guard !matches.isEmpty, steps != 0 else { return self }
        let total = matches.count, wrapped = steps % total
        let startIndex: Int, offset: Int
        if let currentOrdinal {
            startIndex = currentOrdinal - 1
            offset = wrapped
        } else {
            let resolved = Self.ordinal(
                nearestTo: caretAnchorUTF16,
                preferring: steps > 0 ? .next : .previous,
                in: matches
            )
                ?? (steps > 0 ? 1 : total)
            // The anchor resolution *is* the first step, so only the rest are offsets.
            startIndex = resolved - 1
            offset = wrapped - (steps > 0 ? 1 : -1)
        }
        return copy(caret: caretAnchorUTF16, ordinal: ((startIndex + offset) % total + total) % total + 1)
    }

    /// Binary-searches sorted `matches` in O(log M).
    public static func ordinal(
        nearestTo anchor: Int, preferring preference: EditorFindAnchorPreference, in matches: [TextSearchMatch]
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        let idx = lowerBound(forLocation: max(0, anchor), in: matches)
        return preference == .next ? (idx < matches.count ? idx + 1 : 1) : (idx > 0 ? idx : matches.count)
    }

    static func lowerBound(forLocation target: Int, in matches: [TextSearchMatch]) -> Int {
        matches.lowerBound { $0.range.location >= target }
    }

    private func copy(caret: Int, ordinal: Int?, unresolved: Bool = false) -> Self {
        Self(
            retainedMatches: matches, isTruncated: isTruncated, query: query,
            caretAnchorUTF16: caret, preferredOrdinal: ordinal, allowUnresolvedCurrent: unresolved
        )
    }

    private init(
        retainedMatches: [TextSearchMatch], isTruncated: Bool, query: TextSearchQuery,
        caretAnchorUTF16: Int, preferredOrdinal: Int?, allowUnresolvedCurrent: Bool = false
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
