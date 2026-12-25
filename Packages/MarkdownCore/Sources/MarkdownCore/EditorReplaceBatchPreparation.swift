import Foundation

public enum EditorReplaceBatchPreparation {
    public static func prepare(
        session: EditorFindSession,
        source: String,
        replacement: String,
        selection: NSRange,
        isCancelled: @escaping () -> Bool = { false },
        onChunk: @escaping (EditorReplacePreparationChunk) -> Void = { _ in },
        progress: (EditorReplacePreparationProgress) -> Void = { _ in }
    ) -> Result<EditorReplacePreparedBatch, EditorReplaceBatchPreparationFailure> {
        var work = PrepWork(isCancelled: isCancelled, onChunk: onChunk)
        do {
            try work.checkpoint()
            let plan = try work.plan(session: session, source: source, replacement: replacement, progress: progress)
            guard !plan.isNoOp, let enclosing = plan.enclosingRange else {
                try work.checkpoint()
                progress(.init(completedMatchCount: session.total, totalMatchCount: session.total))
                try work.checkCancellation()
                return .success(EditorReplacePreparedBatch(
                    plan: plan, replacementSlice: nil, sourceSnapshot: source,
                    expectedSource: source, postSelection: selection
                ))
            }
            let nsSource = source as NSString
            let postSelection = try work.mappedSelection(
                session: session, plan: plan, selection: selection, sourceLength: nsSource.length
            )
            let slice = try work.buildSlice(nsSource: nsSource, plan: plan, enclosing: enclosing)
            let end = enclosing.location + enclosing.length
            var expected = ""
            expected.reserveCapacity(plan.projectedUTF16Length)
            try work.append(nsSource, range: NSRange(location: 0, length: enclosing.location), to: &expected)
            try work.append(
                slice as NSString,
                range: NSRange(location: 0, length: (slice as NSString).length),
                to: &expected
            )
            try work.append(nsSource, range: NSRange(location: end, length: nsSource.length - end), to: &expected)
            try work.checkpoint()
            progress(.init(completedMatchCount: session.total, totalMatchCount: session.total))
            try work.checkCancellation()
            return .success(EditorReplacePreparedBatch(
                plan: plan, replacementSlice: slice, sourceSnapshot: source,
                expectedSource: expected, postSelection: postSelection
            ))
        } catch let failure as EditorReplaceBatchPreparationFailure {
            return .failure(failure)
        } catch {
            return .failure(.invalidPlan(.projectedLengthOverflow))
        }
    }
}

private struct PrepWork {
    let isCancelled: () -> Bool
    let onChunk: (EditorReplacePreparationChunk) -> Void
    var plannedMatchCount = 0
    var copiedUTF16Count = 0
    var matchesSinceCheck = 0
    var copiedSinceCheck = 0

    mutating func checkpoint() throws {
        onChunk(.init(plannedMatchCount: plannedMatchCount, copiedUTF16Count: copiedUTF16Count))
        try checkCancellation()
        matchesSinceCheck = 0
        copiedSinceCheck = 0
    }

    func checkCancellation() throws {
        if isCancelled() { throw EditorReplaceBatchPreparationFailure.cancelled }
    }

    mutating func plan(
        session: EditorFindSession, source: String, replacement: String,
        progress: (EditorReplacePreparationProgress) -> Void
    ) throws -> EditorReplaceBatchPlan {
        try validateSession(session, replacement: replacement)
        let nsSource = source as NSString
        let replacementLength = (replacement as NSString).length
        let milestones = EditorReplaceSourceConstruction.progressUpdateMilestones(totalMatchCount: session.total)
        var milestoneIndex = 0
        var allRanges: [NSRange] = []
        var differing: [NSRange] = []
        allRanges.reserveCapacity(session.total)
        differing.reserveCapacity(session.total)
        var previousEnd = 0
        var removedLength = 0
        for match in session.matches {
            let end = try validatedMatchEnd(match.range, previousEnd: previousEnd, in: nsSource)
            previousEnd = end
            allRanges.append(match.range)
            if match.range.length != replacementLength
                || nsSource.compare(replacement, options: .literal, range: match.range) != .orderedSame
            {
                differing.append(match.range)
                let (next, overflow) = removedLength.addingReportingOverflow(match.range.length)
                guard !overflow
                else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
                removedLength = next
            }
            try advancePlanProgress(
                total: session.total, milestones: milestones, milestoneIndex: &milestoneIndex, progress: progress
            )
        }
        try checkpoint()
        let projected = try projectedLength(
            sourceLength: nsSource.length, removed: removedLength,
            changedCount: differing.count, replacementLength: replacementLength
        )
        let enclosing = differing.first.flatMap { first in
            differing.last.map { NSRange(location: first.location, length: NSMaxRange($0) - first.location) }
        }
        return EditorReplaceBatchPlan(
            query: session.query, replacement: replacement, allRanges: allRanges, differingRanges: differing,
            changedCount: differing.count, totalCount: session.total,
            enclosingRange: enclosing, projectedUTF16Length: projected
        )
    }

    private func validateSession(_ session: EditorFindSession, replacement: String) throws {
        let validity = EditorReplacePlanning.validateReplacement(replacement)
        guard validity == .valid else {
            throw EditorReplaceBatchPreparationFailure.invalidPlan(.invalidReplacement(validity))
        }
        guard !session.isTruncated, session.total <= EditorFindLimits.retainedMatchCeiling else {
            throw EditorReplaceBatchPreparationFailure.invalidPlan(.truncatedSession)
        }
        guard session.total > 0 else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.emptySession) }
    }

    private func validatedMatchEnd(_ range: NSRange, previousEnd: Int, in nsSource: NSString) throws -> Int {
        guard range.length > 0, range.location >= previousEnd,
              let end = EditorReplacePlanning.rangeEnd(range), end <= nsSource.length,
              isScalarBoundary(range.location, in: nsSource), isScalarBoundary(end, in: nsSource)
        else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.noCurrentMatch) }
        return end
    }

    private mutating func advancePlanProgress(
        total: Int, milestones: [Int], milestoneIndex: inout Int,
        progress: (EditorReplacePreparationProgress) -> Void
    ) throws {
        plannedMatchCount += 1
        matchesSinceCheck += 1
        if matchesSinceCheck == EditorReplaceLimits.cancellationMatchChunk { try checkpoint() }
        if milestoneIndex < milestones.count, plannedMatchCount == milestones[milestoneIndex] {
            if plannedMatchCount < total {
                progress(.init(completedMatchCount: plannedMatchCount, totalMatchCount: total))
                try checkCancellation()
            }
            milestoneIndex += 1
        }
    }

    private func projectedLength(
        sourceLength: Int, removed: Int, changedCount: Int, replacementLength: Int
    ) throws -> Int {
        let (added, addedOverflow) = changedCount.multipliedReportingOverflow(by: replacementLength)
        let (projected, projectedOverflow) = (sourceLength - removed).addingReportingOverflow(added)
        guard !addedOverflow, !projectedOverflow,
              projected <= sourceLength || projected - sourceLength <= EditorReplaceLimits.maximumGrowthUTF16
        else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
        return projected
    }

    mutating func mappedSelection(
        session: EditorFindSession, plan: EditorReplaceBatchPlan, selection: NSRange, sourceLength: Int
    ) throws -> NSRange {
        guard let selectionEnd = EditorReplacePlanning.rangeEnd(selection), selectionEnd <= sourceLength else {
            throw EditorReplaceBatchPreparationFailure.invalidPlan(.noCurrentMatch)
        }
        let currentEnd = session.currentMatch.flatMap { EditorReplacePlanning.rangeEnd($0.range) }
        let anchor = currentEnd ?? selection.location
        let replacementLength = (plan.replacement as NSString).length
        var mapped = anchor
        for range in plan.differingRanges {
            if let currentEnd, range.location >= currentEnd { break }
            if anchor < range.location { break }
            if anchor < NSMaxRange(range) {
                mapped = mapped - (anchor - range.location) + replacementLength
                break
            }
            let (next, overflow) = mapped.addingReportingOverflow(replacementLength - range.length)
            guard !overflow else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
            mapped = next
            matchesSinceCheck += 1
            if matchesSinceCheck == EditorReplaceLimits.cancellationMatchChunk { try checkpoint() }
        }
        try checkpoint()
        return NSRange(location: min(max(0, mapped), plan.projectedUTF16Length), length: 0)
    }

    mutating func buildSlice(nsSource: NSString, plan: EditorReplaceBatchPlan, enclosing: NSRange) throws -> String {
        let nsReplacement = plan.replacement as NSString
        var result = ""
        result.reserveCapacity(max(0, plan.projectedUTF16Length - (nsSource.length - enclosing.length)))
        var cursor = enclosing.location
        for range in plan.differingRanges {
            try append(nsSource, range: NSRange(location: cursor, length: range.location - cursor), to: &result)
            try append(nsReplacement, range: NSRange(location: 0, length: nsReplacement.length), to: &result)
            cursor = NSMaxRange(range)
            matchesSinceCheck += 1
            if matchesSinceCheck == EditorReplaceLimits.cancellationMatchChunk { try checkpoint() }
        }
        try append(nsSource, range: NSRange(location: cursor, length: NSMaxRange(enclosing) - cursor), to: &result)
        try checkpoint()
        return result
    }

    mutating func append(_ source: NSString, range: NSRange, to result: inout String) throws {
        var cursor = range.location
        let end = NSMaxRange(range)
        while cursor < end {
            var count = min(end - cursor, EditorReplaceLimits.cancellationUTF16Chunk - copiedSinceCheck)
            if !isScalarBoundary(cursor + count, in: source) { count -= 1 }
            if count == 0 {
                try checkpoint()
                continue
            }
            result.append(source.substring(with: NSRange(location: cursor, length: count)))
            cursor += count
            let (copied, overflow) = copiedUTF16Count.addingReportingOverflow(count)
            guard !overflow else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
            copiedUTF16Count = copied
            copiedSinceCheck += count
            if copiedSinceCheck == EditorReplaceLimits.cancellationUTF16Chunk { try checkpoint() }
        }
    }

    func isScalarBoundary(_ offset: Int, in source: NSString) -> Bool {
        guard offset > 0, offset < source.length else { return true }
        return !(0xD800 ... 0xDBFF).contains(source.character(at: offset - 1))
            || !(0xDC00 ... 0xDFFF).contains(source.character(at: offset))
    }
}
