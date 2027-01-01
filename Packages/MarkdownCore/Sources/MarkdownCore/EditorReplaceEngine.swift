import Foundation

/// Fixed v1 bounds for in-document Replace (`docs/editor-replace-gates.md` §3.1, §5.3).
public enum EditorReplaceLimits {
    public static let maximumReplacementUTF16Length = 256, cancellationMatchChunk = 64
    /// Maximum UTF-16 growth beyond the already-installed source for one batch.
    public static let maximumGrowthUTF16 = EditorFindLimits.retainedMatchCeiling * maximumReplacementUTF16Length
    public static let cancellationUTF16Chunk = 65536, maximumProgressUpdates = 100
}

/// Whether a replacement field value may be used.
public enum EditorReplaceValueValidity: Equatable, Sendable { case valid, exceedsMaximumUTF16Length, containsNewline }
/// Why a Replace / Replace All plan cannot be built.
public enum EditorReplacePlanRefusal: Equatable, Sendable, Error {
    case invalidReplacement(EditorReplaceValueValidity), emptySession, noCurrentMatch, truncatedSession,
         projectedLengthOverflow
}

/// One current-match replacement. The session is the only match source.
public struct EditorReplaceOneMatchPlan: Equatable, Sendable {
    public let query: TextSearchQuery, match: TextSearchMatch, replacement: String, isLiteralIdentical: Bool,
               resumeUTF16: Int
}

/// Exact-set Replace All plan over a non-truncated `EditorFindSession`.
public struct EditorReplaceBatchPlan: Equatable, Sendable {
    public let query: TextSearchQuery, replacement: String, allRanges: [NSRange], differingRanges: [NSRange]
    public let changedCount: Int, totalCount: Int, enclosingRange: NSRange?, projectedUTF16Length: Int
    public var isNoOp: Bool {
        changedCount == 0
    }
}

/// Post-write Find continuation. `session.currentOrdinal` may be nil while
/// `session.matches` is non-empty.
public struct EditorReplaceContinuation: Equatable, Sendable {
    public let session: EditorFindSession, resumeUTF16: Int, collapsedSelection: NSRange
}

public enum EditorReplaceBatchPreparationFailure: Equatable, Sendable, Error {
    case cancelled, invalidPlan(EditorReplacePlanRefusal)
}

/// Deterministic checkpoint evidence. Counts cover the entire preparation.
public struct EditorReplacePreparationChunk: Equatable,
    Sendable { public let plannedMatchCount: Int, copiedUTF16Count: Int }
public struct EditorReplacePreparationProgress: Equatable,
    Sendable { public let completedMatchCount: Int, totalMatchCount: Int }
/// Everything required for B1's one minimal-enclosing native insertion.
/// The caller owns source/authority fencing and runs preparation off-main.
public struct EditorReplacePreparedBatch: Equatable, Sendable {
    public let plan: EditorReplaceBatchPlan, replacementSlice: String?
    public let sourceSnapshot: String, expectedSource: String, postSelection: NSRange
}

public enum EditorReplacePlanning {
    public static func validateReplacement(_ replacement: String) -> EditorReplaceValueValidity {
        if replacement.contains(where: \.isNewline) { return .containsNewline }
        return (replacement as NSString).length > EditorReplaceLimits.maximumReplacementUTF16Length
            ? .exceedsMaximumUTF16Length : .valid
    }

    public static func slice(_ source: String, range: NSRange) -> String? {
        let ns = source as NSString
        guard let end = rangeEnd(range), end <= ns.length else { return nil }
        return ns.substring(with: range)
    }

    static func rangeEnd(_ range: NSRange) -> Int? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        let (end, overflow) = range.location.addingReportingOverflow(range.length)
        return overflow ? nil : end
    }

    public static func isLiteralIdentical(source: String, range: NSRange, replacement: String) -> Bool {
        let ns = source as NSString
        guard let end = rangeEnd(range), end <= ns.length else { return false }
        return isIdentical(ns, range: range, replacement: replacement, repLen: (replacement as NSString).length)
    }

    static func isIdentical(_ ns: NSString, range: NSRange, replacement: String, repLen: Int) -> Bool {
        range.length == repLen && ns.compare(replacement, options: .literal, range: range) == .orderedSame
    }

    static func projectedLength(sourceLength: Int, removed: Int, changedCount: Int, replacementLength: Int) -> Int? {
        guard removed <= sourceLength else { return nil }
        let (added, addOv) = changedCount.multipliedReportingOverflow(by: replacementLength)
        let (proj, projOv) = (sourceLength - removed).addingReportingOverflow(added)
        guard !addOv, !projOv,
              proj <= sourceLength || proj - sourceLength <= EditorReplaceLimits.maximumGrowthUTF16 else { return nil }
        return proj
    }
}

/// Pure Replace planner. Consumes `EditorFindSession` matches; does not search.
public enum EditorReplacePlanner {
    public static func planOneMatch(
        session: EditorFindSession, source: String, replacement: String
    ) -> Result<EditorReplaceOneMatchPlan, EditorReplacePlanRefusal> {
        let validity = EditorReplacePlanning.validateReplacement(replacement)
        guard validity == .valid else { return .failure(.invalidReplacement(validity)) }
        guard session.total > 0 else { return .failure(.emptySession) }
        let ns = source as NSString
        guard let match = session.currentMatch, let matchEnd = EditorReplacePlanning.rangeEnd(match.range),
              matchEnd <= ns.length
        else { return .failure(.noCurrentMatch) }
        let repLen = (replacement as NSString).length
        let identical = EditorReplacePlanning.isIdentical(
            ns,
            range: match.range,
            replacement: replacement,
            repLen: repLen
        )
        let resume: Int
        if identical {
            resume = matchEnd
        } else {
            let (val, ov) = match.range.location.addingReportingOverflow(repLen)
            guard !ov, EditorReplaceSourceConstruction.projectedUTF16Length(
                sourceLength: ns.length, ranges: [match.range], replacementUTF16Length: repLen
            ) != nil else { return .failure(.projectedLengthOverflow) }
            resume = val
        }
        return .success(EditorReplaceOneMatchPlan(
            query: session.query, match: match, replacement: replacement, isLiteralIdentical: identical,
            resumeUTF16: resume
        ))
    }

    public static func planBatch(
        session: EditorFindSession, source: String, replacement: String
    ) -> Result<EditorReplaceBatchPlan, EditorReplacePlanRefusal> {
        let validity = EditorReplacePlanning.validateReplacement(replacement)
        guard validity == .valid else { return .failure(.invalidReplacement(validity)) }
        guard !session.isTruncated else { return .failure(.truncatedSession) }
        guard session.total > 0 else { return .failure(.emptySession) }
        let ns = source as NSString, repLen = (replacement as NSString).length
        var all: [NSRange] = [], diff: [NSRange] = []
        all.reserveCapacity(session.total)
        diff.reserveCapacity(session.total)
        for match in session.matches {
            guard let end = EditorReplacePlanning.rangeEnd(match.range),
                  end <= ns.length else { return .failure(.noCurrentMatch) }
            all.append(match.range)
            if !EditorReplacePlanning
                .isIdentical(ns, range: match.range, replacement: replacement, repLen: repLen)
            {
                diff.append(match.range)
            }
        }
        guard let projected = EditorReplaceSourceConstruction.projectedUTF16Length(
            sourceLength: ns.length, ranges: diff, replacementUTF16Length: repLen
        ) else { return .failure(.projectedLengthOverflow) }
        return .success(EditorReplaceBatchPlan(
            query: session.query, replacement: replacement, allRanges: all, differingRanges: diff,
            changedCount: diff.count, totalCount: session.total,
            enclosingRange: EditorReplaceSourceConstruction.enclosingRange(of: diff), projectedUTF16Length: projected
        ))
    }
}

public enum EditorReplaceSourceConstruction {
    public static func enclosingRange(of ranges: [NSRange]) -> NSRange? {
        guard let valid = validatedRanges(ranges), let first = valid.first, let last = valid.last else { return nil }
        return NSRange(first.lowerBound, last.upperBound - first.lowerBound)
    }

    public static func projectedUTF16Length(sourceLength: Int, ranges: [NSRange], replacementUTF16Length: Int) -> Int? {
        guard replacementUTF16Length >= 0,
              let valid = validatedRanges(ranges, lengthBound: sourceLength) else { return nil }
        var removed = 0
        for range in valid {
            let (next, ov) = removed.addingReportingOverflow(range.count)
            if ov { return nil }
            removed = next
        }
        return EditorReplacePlanning.projectedLength(
            sourceLength: sourceLength, removed: removed, changedCount: ranges.count,
            replacementLength: replacementUTF16Length
        )
    }

    public static func replacedSource(_ source: String, ranges: [NSRange], replacement: String) -> String? {
        replacedSlice(
            source,
            enclosing: NSRange(0, (source as NSString).length),
            ranges: ranges,
            replacement: replacement
        )
    }

    /// Builds only the local replacement text for R0 candidate B1's one native edit.
    /// Ranges use absolute source UTF-16 offsets; gaps inside `enclosing` are preserved.
    /// Empty ranges return the unchanged slice. Invalid or escaping ranges fail closed.
    public static func replacedSlice(_ source: String, enclosing: NSRange, ranges: [NSRange],
                                     replacement: String) -> String?
    {
        let ns = source as NSString
        guard let end = EditorReplacePlanning.rangeEnd(enclosing), end <= ns.length,
              let valid = validatedRanges(ranges, lengthBound: end),
              valid.first.map({ $0.lowerBound >= enclosing.location }) ?? true else { return nil }
        var cur = enclosing.location, parts: [String] = []
        parts.reserveCapacity(valid.count * 2 + 1)
        for range in valid {
            if range.lowerBound > cur { parts.append(ns.slice(cur, range.lowerBound - cur)) }
            parts.append(replacement)
            cur = range.upperBound
        }
        if cur < end { parts.append(ns.slice(cur, end - cur)) }
        return parts.joined()
    }

    /// Maps a pre-write UTF-16 offset through a batch of differing ranges.
    public static func mapUTF16Offset(_ offset: Int, through ranges: [NSRange], replacementUTF16Length: Int) -> Int? {
        guard offset >= 0, replacementUTF16Length >= 0, let valid = validatedRanges(ranges) else { return nil }
        var mapped = offset
        for range in valid {
            if offset < range.lowerBound { return mapped }
            let (delta, dOv) = replacementUTF16Length.subtractingReportingOverflow(range.count)
            if dOv { return nil }
            if offset < range.upperBound {
                let (start, sOv) = mapped.subtractingReportingOverflow(offset - range.lowerBound)
                if sOv { return nil }
                let (res, ov) = start.addingReportingOverflow(replacementUTF16Length)
                return ov ? nil : res
            }
            let (next, ov) = mapped.addingReportingOverflow(delta)
            if ov { return nil }
            mapped = next
        }
        return mapped
    }

    /// Whether an off-main plan must check cancellation before doing more work.
    ///
    /// Cancellation cadence and visible progress cadence are intentionally separate:
    /// coalescing progress to 100 updates must never create a cancellation blind spot.
    public static func shouldCheckCancellation(plannedMatchesSinceLastCheck: Int,
                                               copiedUTF16SinceLastCheck: Int) -> Bool
    {
        plannedMatchesSinceLastCheck >= EditorReplaceLimits.cancellationMatchChunk
            || copiedUTF16SinceLastCheck >= EditorReplaceLimits.cancellationUTF16Chunk
    }

    /// At most 100 monotonically increasing visible-progress milestones, including `total`.
    /// Distribute the remainder into the earliest intervals (250 => 3...150, 152...250).
    /// This pure schedule is independent of WorkspaceKit's candidate-progress stride.
    public static func progressUpdateMilestones(totalMatchCount: Int) -> [Int] {
        guard totalMatchCount > 0 else { return [] }
        let count = min(totalMatchCount, EditorReplaceLimits.maximumProgressUpdates)
        let quot = totalMatchCount / count, rem = totalMatchCount % count
        return (1 ... count).map { $0 * quot + min($0, rem) }
    }

    /// Validate the entire list before consumers may return early (e.g. offset mapping).
    private static func validatedRanges(_ ranges: [NSRange], lengthBound: Int? = nil) -> [Range<Int>]? {
        if let lengthBound, lengthBound < 0 { return nil }
        var prevEnd = 0, out: [Range<Int>] = []
        out.reserveCapacity(ranges.count)
        for range in ranges {
            guard range.location >= prevEnd, let end = EditorReplacePlanning.rangeEnd(range),
                  lengthBound.map({ end <= $0 }) ?? true else { return nil }
            out.append(range.location ..< end)
            prevEnd = end
        }
        return out
    }
}

public enum EditorReplaceContinuationPlanning {
    /// Source-changing single Replace: one full existing-engine rescan, no wrap.
    public static func afterOneReplace(plan: EditorReplaceOneMatchPlan,
                                       postWriteSource: String) -> EditorReplaceContinuation
    {
        continuation(
            from: EditorFindSession.search(in: postWriteSource, query: plan.query, caretAnchorUTF16: plan.resumeUTF16),
            resumeUTF16: plan.resumeUTF16
        )
    }

    /// Literal-identical single Replace: no rescan; advance in the retained set.
    public static func afterLiteralIdentical(plan: EditorReplaceOneMatchPlan,
                                             session: EditorFindSession) -> EditorReplaceContinuation
    {
        continuation(from: session, resumeUTF16: plan.resumeUTF16)
    }

    /// Replace All: one rescan, current always nil, caret mapped through the batch.
    public static func afterBatch(
        plan: EditorReplaceBatchPlan, preWriteCurrentMatch: TextSearchMatch?, preWriteCaretUTF16: Int,
        postWriteSource: String
    ) -> EditorReplaceContinuation {
        let repLen = (plan.replacement as NSString).length
        let mapped: Int = if let curEnd = preWriteCurrentMatch.flatMap({ EditorReplacePlanning.rangeEnd($0.range) }) {
            EditorReplaceSourceConstruction.mapUTF16Offset(
                curEnd, through: Array(plan.differingRanges.prefix { $0.location < curEnd }),
                replacementUTF16Length: repLen
            ) ?? curEnd
        } else {
            EditorReplaceSourceConstruction.mapUTF16Offset(
                preWriteCaretUTF16, through: plan.differingRanges, replacementUTF16Length: repLen
            ) ?? preWriteCaretUTF16
        }
        let clamped = min(max(0, mapped), (postWriteSource as NSString).length)
        let rescanned = EditorFindSession.search(in: postWriteSource, query: plan.query, caretAnchorUTF16: clamped)
            .withUnresolvedCurrent(caretAnchorUTF16: clamped)
        return EditorReplaceContinuation(
            session: rescanned,
            resumeUTF16: clamped,
            collapsedSelection: NSRange(clamped, 0)
        )
    }

    private static func continuation(from session: EditorFindSession, resumeUTF16: Int) -> EditorReplaceContinuation {
        let idx = EditorFindSession.lowerBound(forLocation: resumeUTF16, in: session.matches)
        let resolved = idx < session.matches.count
            ? session.withCurrentOrdinal(idx + 1, caretAnchorUTF16: resumeUTF16)
            : session.withUnresolvedCurrent(caretAnchorUTF16: resumeUTF16)
        let anchor = max(0, resumeUTF16)
        return EditorReplaceContinuation(session: resolved, resumeUTF16: anchor, collapsedSelection: NSRange(anchor, 0))
    }
}
