import Foundation

public enum EditorReplaceBatchPreparation {
    public static func prepare(
        session: EditorFindSession, source: String, replacement: String, selection: NSRange,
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
                try work.checkCancel()
                return .success(.init(
                    plan: plan,
                    replacementSlice: nil,
                    sourceSnapshot: source,
                    expectedSource: source,
                    postSelection: selection
                ))
            }
            let ns = source as NSString
            let postSelection = try work.mappedSelection(
                session: session,
                plan: plan,
                selection: selection,
                sourceLength: ns.length
            )
            let slice = try work.buildSlice(ns: ns, plan: plan, enclosing: enclosing)
            let end = NSMaxRange(enclosing)
            var expected = ""; expected.reserveCapacity(plan.projectedUTF16Length)
            try work.append(ns, range: NSRange(0, enclosing.location), to: &expected)
            try work.append(slice as NSString, range: NSRange(0, (slice as NSString).length), to: &expected)
            try work.append(ns, range: NSRange(end, ns.length - end), to: &expected)
            try work.checkpoint()
            progress(.init(completedMatchCount: session.total, totalMatchCount: session.total))
            try work.checkCancel()
            return .success(.init(
                plan: plan,
                replacementSlice: slice,
                sourceSnapshot: source,
                expectedSource: expected,
                postSelection: postSelection
            ))
        } catch let failure as EditorReplaceBatchPreparationFailure {
            return .failure(failure)
        } catch {
            return .failure(.invalidPlan(.projectedLengthOverflow))
        }
    }
}

private struct PrepWork {
    let isCancelled: () -> Bool, onChunk: (EditorReplacePreparationChunk) -> Void
    var planned = 0, copied = 0, matchesSince = 0, copiedSince = 0

    mutating func checkpoint() throws {
        onChunk(.init(plannedMatchCount: planned, copiedUTF16Count: copied))
        try checkCancel()
        matchesSince = 0; copiedSince = 0
    }

    func checkCancel() throws {
        if isCancelled() { throw EditorReplaceBatchPreparationFailure.cancelled }
    }

    mutating func plan(
        session: EditorFindSession, source: String, replacement: String,
        progress: (EditorReplacePreparationProgress) -> Void
    ) throws -> EditorReplaceBatchPlan {
        let val = EditorReplacePlanning.validateReplacement(replacement)
        guard val == .valid else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.invalidReplacement(val)) }
        guard !session.isTruncated, session.total <= EditorFindLimits.retainedMatchCeiling else {
            throw EditorReplaceBatchPreparationFailure.invalidPlan(.truncatedSession)
        }
        guard session.total > 0 else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.emptySession) }
        let ns = source as NSString, repLen = (replacement as NSString).length
        let milestones = EditorReplaceSourceConstruction.progressUpdateMilestones(totalMatchCount: session.total)
        var mIdx = 0, all: [NSRange] = [], diff: [NSRange] = [], prevEnd = 0, removed = 0
        all.reserveCapacity(session.total); diff.reserveCapacity(session.total)
        for match in session.matches {
            let (rng, end) = try validatedMatchRange(match.range, prevEnd: prevEnd, in: ns)
            prevEnd = end; all.append(rng)
            if !EditorReplacePlanning.isIdentical(ns, range: rng, replacement: replacement, repLen: repLen) {
                diff.append(rng)
                let (next, ov) = removed.addingReportingOverflow(rng.length)
                guard !ov else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
                removed = next
            }
            planned += 1; matchesSince += 1
            if matchesSince == EditorReplaceLimits.cancellationMatchChunk { try checkpoint() }
            if mIdx < milestones.count, planned == milestones[mIdx] {
                if planned < session.total {
                    progress(.init(completedMatchCount: planned, totalMatchCount: session.total))
                    try checkCancel()
                }
                mIdx += 1
            }
        }
        try checkpoint()
        guard let projected = EditorReplacePlanning.projectedLength(
            sourceLength: ns.length, removed: removed, changedCount: diff.count, replacementLength: repLen
        ) else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
        let enclosing = diff.first.flatMap { first in diff.last.map { NSRange(
            first.location,
            NSMaxRange($0) - first.location
        ) } }
        return EditorReplaceBatchPlan(
            query: session.query, replacement: replacement, allRanges: all, differingRanges: diff,
            changedCount: diff.count, totalCount: session.total, enclosingRange: enclosing,
            projectedUTF16Length: projected
        )
    }

    private func validatedMatchRange(_ rng: NSRange, prevEnd: Int, in ns: NSString) throws -> (NSRange, Int) {
        guard rng.length > 0, rng.location >= prevEnd,
              let end = EditorReplacePlanning.rangeEnd(rng), end <= ns.length,
              isScalarBoundary(rng.location, in: ns), isScalarBoundary(end, in: ns)
        else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.noCurrentMatch) }
        return (rng, end)
    }

    mutating func mappedSelection(
        session: EditorFindSession, plan: EditorReplaceBatchPlan, selection: NSRange, sourceLength: Int
    ) throws -> NSRange {
        guard let selEnd = EditorReplacePlanning.rangeEnd(selection), selEnd <= sourceLength else {
            throw EditorReplaceBatchPreparationFailure.invalidPlan(.noCurrentMatch)
        }
        let curEnd = session.currentMatch.flatMap { EditorReplacePlanning.rangeEnd($0.range) }
        let anchor = curEnd ?? selection.location, repLen = (plan.replacement as NSString).length
        var mapped = anchor
        for rng in plan.differingRanges {
            if let curEnd, rng.location >= curEnd { break }
            if anchor < rng.location { break }
            if anchor < NSMaxRange(rng) { mapped = mapped - (anchor - rng.location) + repLen; break }
            let (next, ov) = mapped.addingReportingOverflow(repLen - rng.length)
            guard !ov else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
            mapped = next; matchesSince += 1
            if matchesSince == EditorReplaceLimits.cancellationMatchChunk { try checkpoint() }
        }
        try checkpoint()
        return NSRange(min(max(0, mapped), plan.projectedUTF16Length), 0)
    }

    mutating func buildSlice(ns: NSString, plan: EditorReplaceBatchPlan, enclosing: NSRange) throws -> String {
        let nsRep = plan.replacement as NSString
        var out = ""; out.reserveCapacity(max(0, plan.projectedUTF16Length - (ns.length - enclosing.length)))
        var cur = enclosing.location
        for rng in plan.differingRanges {
            try append(ns, range: NSRange(cur, rng.location - cur), to: &out)
            try append(nsRep, range: NSRange(0, nsRep.length), to: &out)
            cur = NSMaxRange(rng); matchesSince += 1
            if matchesSince == EditorReplaceLimits.cancellationMatchChunk { try checkpoint() }
        }
        try append(ns, range: NSRange(cur, NSMaxRange(enclosing) - cur), to: &out)
        try checkpoint()
        return out
    }

    mutating func append(_ src: NSString, range: NSRange, to out: inout String) throws {
        var cur = range.location, end = NSMaxRange(range)
        while cur < end {
            var cnt = min(end - cur, EditorReplaceLimits.cancellationUTF16Chunk - copiedSince)
            if !isScalarBoundary(cur + cnt, in: src) { cnt -= 1 }
            if cnt == 0 { try checkpoint(); continue }
            out.append(src.slice(cur, cnt)); cur += cnt
            let (next, ov) = copied.addingReportingOverflow(cnt)
            guard !ov else { throw EditorReplaceBatchPreparationFailure.invalidPlan(.projectedLengthOverflow) }
            copied = next; copiedSince += cnt
            if copiedSince == EditorReplaceLimits.cancellationUTF16Chunk { try checkpoint() }
        }
    }

    func isScalarBoundary(_ off: Int, in src: NSString) -> Bool {
        off <= 0 || off >= src.length
            || !UTF16.isLeadSurrogate(src.character(at: off - 1)) || !UTF16.isTrailSurrogate(src.character(at: off))
    }
}
