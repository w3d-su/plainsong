import Foundation

public enum EditorReplacePlanning {
    public static func validateReplacement(_ replacement: String) -> EditorReplaceValueValidity {
        if TextSearchInputValidation.containsNewline(replacement) { return .containsNewline }
        if (replacement as NSString).length > EditorReplaceLimits.maximumReplacementUTF16Length {
            return .exceedsMaximumUTF16Length
        }
        return .valid
    }

    public static func slice(_ source: String, range: NSRange) -> String? {
        let nsSource = source as NSString
        guard let end = rangeEnd(range), end <= nsSource.length else { return nil }
        return nsSource.substring(with: range)
    }

    static func rangeEnd(_ range: NSRange) -> Int? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        let (end, overflow) = range.location.addingReportingOverflow(range.length)
        return overflow ? nil : end
    }

    public static func isLiteralIdentical(source: String, range: NSRange, replacement: String) -> Bool {
        let nsSource = source as NSString
        guard let end = rangeEnd(range), end <= nsSource.length else { return false }
        return range.length == (replacement as NSString).length
            && nsSource.compare(replacement, options: .literal, range: range) == .orderedSame
    }
}

public enum EditorReplacePlanner {
    public static func planOneMatch(
        session: EditorFindSession,
        source: String,
        replacement: String
    ) -> Result<EditorReplaceOneMatchPlan, EditorReplacePlanRefusal> {
        let validity = EditorReplacePlanning.validateReplacement(replacement)
        guard validity == .valid else { return .failure(.invalidReplacement(validity)) }
        guard session.total > 0 else { return .failure(.emptySession) }
        let nsSource = source as NSString
        guard let match = session.currentMatch,
              let matchEnd = EditorReplacePlanning.rangeEnd(match.range),
              matchEnd <= nsSource.length
        else { return .failure(.noCurrentMatch) }

        let replacementLength = (replacement as NSString).length
        let identical = match.range.length == replacementLength
            && nsSource.compare(replacement, options: .literal, range: match.range) == .orderedSame
        let resume: Int
        if identical {
            resume = matchEnd
        } else {
            let (value, overflow) = match.range.location.addingReportingOverflow(replacementLength)
            guard !overflow,
                  EditorReplaceSourceConstruction.projectedUTF16Length(
                      sourceLength: nsSource.length, ranges: [match.range], replacementUTF16Length: replacementLength
                  ) != nil
            else { return .failure(.projectedLengthOverflow) }
            resume = value
        }
        return .success(EditorReplaceOneMatchPlan(
            query: session.query, match: match, replacement: replacement,
            isLiteralIdentical: identical, resumeUTF16: resume
        ))
    }

    public static func planBatch(
        session: EditorFindSession,
        source: String,
        replacement: String
    ) -> Result<EditorReplaceBatchPlan, EditorReplacePlanRefusal> {
        let validity = EditorReplacePlanning.validateReplacement(replacement)
        guard validity == .valid else { return .failure(.invalidReplacement(validity)) }
        guard !session.isTruncated else { return .failure(.truncatedSession) }
        guard session.total > 0 else { return .failure(.emptySession) }
        let nsSource = source as NSString
        let replacementLength = (replacement as NSString).length
        var allRanges: [NSRange] = []
        var differing: [NSRange] = []
        allRanges.reserveCapacity(session.total)
        differing.reserveCapacity(session.total)
        for match in session.matches {
            let range = match.range
            guard let end = EditorReplacePlanning.rangeEnd(range), end <= nsSource.length else {
                return .failure(.noCurrentMatch)
            }
            allRanges.append(range)
            if range.length != replacementLength
                || nsSource.compare(replacement, options: .literal, range: range) != .orderedSame
            {
                differing.append(range)
            }
        }
        guard let projected = EditorReplaceSourceConstruction.projectedUTF16Length(
            sourceLength: nsSource.length, ranges: differing, replacementUTF16Length: replacementLength
        ) else { return .failure(.projectedLengthOverflow) }
        return .success(EditorReplaceBatchPlan(
            query: session.query, replacement: replacement, allRanges: allRanges, differingRanges: differing,
            changedCount: differing.count, totalCount: session.total,
            enclosingRange: EditorReplaceSourceConstruction.enclosingRange(of: differing),
            projectedUTF16Length: projected
        ))
    }
}

public enum EditorReplaceSourceConstruction {
    public static func enclosingRange(of ranges: [NSRange]) -> NSRange? {
        guard let validated = validatedRanges(ranges), let first = validated.first, let last = validated.last else {
            return nil
        }
        return NSRange(location: first.lowerBound, length: last.upperBound - first.lowerBound)
    }

    public static func projectedUTF16Length(
        sourceLength: Int, ranges: [NSRange], replacementUTF16Length: Int
    ) -> Int? {
        guard replacementUTF16Length >= 0, let validated = validatedRanges(ranges, lengthBound: sourceLength) else {
            return nil
        }
        var removed = 0
        for range in validated {
            let (next, overflow) = removed.addingReportingOverflow(range.count)
            if overflow { return nil }
            removed = next
        }
        guard removed <= sourceLength else { return nil }
        let (added, addedOverflow) = ranges.count.multipliedReportingOverflow(by: replacementUTF16Length)
        let (projected, projectedOverflow) = (sourceLength - removed).addingReportingOverflow(added)
        guard !addedOverflow, !projectedOverflow,
              projected <= sourceLength || projected - sourceLength <= EditorReplaceLimits.maximumGrowthUTF16
        else { return nil }
        return projected
    }

    public static func replacedSource(_ source: String, ranges: [NSRange], replacement: String) -> String? {
        replacedSlice(source, enclosing: NSRange(location: 0, length: (source as NSString).length),
                      ranges: ranges, replacement: replacement)
    }

    public static func replacedSlice(
        _ source: String, enclosing: NSRange, ranges: [NSRange], replacement: String
    ) -> String? {
        let nsSource = source as NSString
        guard let enclosingEnd = EditorReplacePlanning.rangeEnd(enclosing),
              enclosingEnd <= nsSource.length,
              let validated = validatedRanges(ranges, lengthBound: enclosingEnd),
              validated.first.map({ $0.lowerBound >= enclosing.location }) ?? true
        else { return nil }
        var cursor = enclosing.location
        var parts: [String] = []
        parts.reserveCapacity(validated.count * 2 + 1)
        for range in validated {
            if range.lowerBound > cursor {
                parts.append(nsSource.substring(with: NSRange(location: cursor, length: range.lowerBound - cursor)))
            }
            parts.append(replacement)
            cursor = range.upperBound
        }
        if cursor < enclosingEnd {
            parts.append(nsSource.substring(with: NSRange(location: cursor, length: enclosingEnd - cursor)))
        }
        return parts.joined()
    }

    public static func mapUTF16Offset(
        _ offset: Int, through ranges: [NSRange], replacementUTF16Length: Int
    ) -> Int? {
        guard offset >= 0, replacementUTF16Length >= 0, let validated = validatedRanges(ranges) else { return nil }
        var mapped = offset
        for range in validated {
            if offset < range.lowerBound { return mapped }
            let (delta, deltaOverflow) = replacementUTF16Length.subtractingReportingOverflow(range.count)
            if deltaOverflow { return nil }
            if offset < range.upperBound {
                let (start, startOverflow) = mapped.subtractingReportingOverflow(offset - range.lowerBound)
                if startOverflow { return nil }
                let (result, overflow) = start.addingReportingOverflow(replacementUTF16Length)
                return overflow ? nil : result
            }
            let (next, overflow) = mapped.addingReportingOverflow(delta)
            if overflow { return nil }
            mapped = next
        }
        return mapped
    }

    public static func shouldCheckCancellation(
        plannedMatchesSinceLastCheck: Int, copiedUTF16SinceLastCheck: Int
    ) -> Bool {
        plannedMatchesSinceLastCheck >= EditorReplaceLimits.cancellationMatchChunk
            || copiedUTF16SinceLastCheck >= EditorReplaceLimits.cancellationUTF16Chunk
    }

    public static func progressUpdateMilestones(totalMatchCount: Int) -> [Int] {
        guard totalMatchCount > 0 else { return [] }
        let updateCount = min(totalMatchCount, EditorReplaceLimits.maximumProgressUpdates)
        let quotient = totalMatchCount / updateCount
        let remainder = totalMatchCount % updateCount
        return (1 ... updateCount).map { $0 * quotient + min($0, remainder) }
    }

    private static func validatedRanges(_ ranges: [NSRange], lengthBound: Int? = nil) -> [Range<Int>]? {
        if let lengthBound, lengthBound < 0 { return nil }
        var previousEnd = 0
        var validated: [Range<Int>] = []
        validated.reserveCapacity(ranges.count)
        for range in ranges {
            guard range.location >= previousEnd,
                  let end = EditorReplacePlanning.rangeEnd(range),
                  lengthBound.map({ end <= $0 }) ?? true
            else { return nil }
            validated.append(range.location ..< end)
            previousEnd = end
        }
        return validated
    }
}

public enum EditorReplaceContinuationPlanning {
    public static func afterOneReplace(
        plan: EditorReplaceOneMatchPlan, postWriteSource: String
    ) -> EditorReplaceContinuation {
        let rescanned = EditorFindSession.search(
            in: postWriteSource, query: plan.query, caretAnchorUTF16: plan.resumeUTF16
        )
        return continuation(from: rescanned, resumeUTF16: plan.resumeUTF16, minimumStart: plan.resumeUTF16)
    }

    public static func afterLiteralIdentical(
        plan: EditorReplaceOneMatchPlan, session: EditorFindSession
    ) -> EditorReplaceContinuation {
        continuation(from: session, resumeUTF16: plan.resumeUTF16, minimumStart: plan.resumeUTF16)
    }

    public static func afterBatch(
        plan: EditorReplaceBatchPlan,
        preWriteCurrentMatch: TextSearchMatch?,
        preWriteCaretUTF16: Int,
        postWriteSource: String
    ) -> EditorReplaceContinuation {
        let replacementLength = (plan.replacement as NSString).length
        let mapped: Int = if let current = preWriteCurrentMatch,
                             let currentEnd = EditorReplacePlanning.rangeEnd(current.range)
        {
            EditorReplaceSourceConstruction.mapUTF16Offset(
                currentEnd,
                through: Array(plan.differingRanges.prefix { $0.location < currentEnd }),
                replacementUTF16Length: replacementLength
            ) ?? currentEnd
        } else {
            EditorReplaceSourceConstruction.mapUTF16Offset(
                preWriteCaretUTF16, through: plan.differingRanges, replacementUTF16Length: replacementLength
            ) ?? preWriteCaretUTF16
        }
        let clamped = min(max(0, mapped), (postWriteSource as NSString).length)
        let rescanned = EditorFindSession.search(
            in: postWriteSource, query: plan.query, caretAnchorUTF16: clamped
        ).withUnresolvedCurrent(caretAnchorUTF16: clamped)
        return EditorReplaceContinuation(
            session: rescanned, resumeUTF16: clamped, collapsedSelection: NSRange(location: clamped, length: 0)
        )
    }

    private static func continuation(
        from session: EditorFindSession, resumeUTF16: Int, minimumStart: Int
    ) -> EditorReplaceContinuation {
        let idx = EditorFindSession.lowerBound(forLocation: minimumStart, in: session.matches)
        let resolved = idx < session.matches.count
            ? session.withCurrentOrdinal(idx + 1, caretAnchorUTF16: resumeUTF16)
            : session.withUnresolvedCurrent(caretAnchorUTF16: resumeUTF16)
        let anchor = max(0, resumeUTF16)
        return EditorReplaceContinuation(
            session: resolved, resumeUTF16: anchor, collapsedSelection: NSRange(location: anchor, length: 0)
        )
    }
}
