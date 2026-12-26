import Foundation
import MarkdownCore

struct WorkspaceSearchPipeline {
    let request: WorkspaceSearchRequest
    let reader: any WorkspaceSearchFileReading
    let continuation: AsyncStream<WorkspaceSearchEvent>.Continuation
    let failureInjector: WorkspaceSearchPipelineFailureInjector
    let cache: WorkspaceSearchCache?

    private var context: WorkspaceSearchContext {
        WorkspaceSearchContext(
            rootIdentity: request.rootIdentity,
            workspaceGeneration: request.workspaceGeneration,
            queryGeneration: request.queryGeneration
        )
    }

    func run() async throws {
        if let validationError = validationError(for: request.query) {
            try yield(.validationFailure(context, validationError))
            return
        }

        let planKey = cache.map { _ in WorkspaceSearchCache.makeKey(for: request) }
        let plan = try await resolvePlan(planKey: planKey)
        try failureInjector.checkpoint(.afterPlanning)
        try await execute(plan: plan, planKey: planKey)
    }

    private func resolvePlan(planKey: WorkspaceSearchCache.PlanKey?) async throws -> WorkspaceSearchCandidatePlan {
        if let cache, let planKey, let cachedBase = cache.lookupPlan(for: planKey) {
            return WorkspaceSearchCandidatePlanner.bindOverlays(request.dirtyOverlays, to: cachedBase)
        }
        let basePlan = try await WorkspaceSearchCandidatePlanner.makeBasePlan(
            snapshot: request.snapshot,
            rootAuthority: request.rootAuthority,
            limits: request.limits,
            reader: reader
        )
        if let cache, let planKey { cache.storePlan(basePlan, for: planKey) }
        return WorkspaceSearchCandidatePlanner.bindOverlays(request.dirtyOverlays, to: basePlan)
    }

    private func execute(plan: WorkspaceSearchCandidatePlan, planKey: WorkspaceSearchCache.PlanKey?) async throws {
        let candidates: [(Int, WorkspaceSearchCandidate)] = plan.items.enumerated().compactMap { index, item in
            guard case let .candidate(_, candidate) = item else { return nil }
            return (index, candidate)
        }
        let perFileLimit = max(0, request.limits.maximumMatchesPerFile)
        let config = SearchRunConfig(
            request: request,
            reader: reader,
            cache: cache,
            planKey: planKey,
            prefilter: RawUTF8Prefilter(query: request.query),
            accountingOnly: SearchAtomicFlag(),
            runMatchingInWorker: failureInjector.isDisabled,
            perFileMatcherLimit: perFileLimit < Int.max ? max(1, perFileLimit + 1) : Int.max,
            failureInjector: failureInjector,
            context: context
        )
        var state = SearchExecutionState()

        if config.canBatchExecute(candidatesCount: candidates.count) {
            try await executeBatched(plan: plan, candidates: candidates, config: config, state: &state)
        } else {
            try await executeWindowed(plan: plan, candidates: candidates, config: config, state: &state)
        }

        try Task.checkCancellation()
        try emitProgressIfNeeded(for: plan, state: &state, forceFinal: true)
        try yield(.completed(context, state.summary(for: plan)))
    }
}

private extension WorkspaceSearchPipeline {
    struct WindowedRun {
        let candidates: [(Int, WorkspaceSearchCandidate)]
        let config: SearchRunConfig
    }

    struct MatchedFileData {
        let relativePath: String
        let discovered: [TextSearchMatch]
        let fileAuthority: WorkspaceSearchFileAuthority?
    }

    /// Runs batched parallel worker tasks when using the production disk reader without
    /// fault-injection hooks, amortizing Swift Task creation and actor-hop overhead across chunks.
    func executeBatched(
        plan: WorkspaceSearchCandidatePlan,
        candidates: [(Int, WorkspaceSearchCandidate)],
        config: SearchRunConfig,
        state: inout SearchExecutionState
    ) async throws {
        let workerCount = min(candidates.count, max(1, config.concurrencyLimit))
        let batchSize = max(16, min(128, (candidates.count + workerCount * 4 - 1) / (workerCount * 4)))
        let batches: [ArraySlice<(Int, WorkspaceSearchCandidate)>] = stride(
            from: 0, to: candidates.count, by: batchSize
        ).map { candidates[$0 ..< min($0 + batchSize, candidates.count)] }

        var scheduler = SearchBatchScheduler(batches: batches, workerCount: workerCount, config: config)
        try await withThrowingTaskGroup(of: (Int, [SearchWorkerOutcome]).self) { group in
            defer { group.cancelAll() }
            try scheduler.enqueue(into: &group, state: &state)

            for planIndex in plan.items.indices {
                try Task.checkCancellation()
                switch plan.items[planIndex] {
                case .ignored:
                    state.completedFileCount += 1
                case let .skipped(_, skipped):
                    try recordSkipped(skipped, state: &state)
                    state.completedFileCount += 1
                case .candidate:
                    let outcome = try await scheduler.nextOutcome(for: planIndex, group: &group, state: &state)
                    state.recordDiskRead(outcome.diskReadByteCount)
                    try processPayload(outcome.payload, config: config, state: &state)
                    state.completedFileCount += 1
                }
                try emitProgressIfNeeded(for: plan, state: &state)
            }
        }
    }

    func executeWindowed(
        plan: WorkspaceSearchCandidatePlan,
        candidates: [(Int, WorkspaceSearchCandidate)],
        config: SearchRunConfig,
        state: inout SearchExecutionState
    ) async throws {
        let run = WindowedRun(candidates: candidates, config: config)
        try await withThrowingTaskGroup(of: SearchWorkerOutcome.self) { group in
            defer {
                group.cancelAll()
                state.buffered.removeAll(keepingCapacity: false)
            }
            try schedule(run: run, group: &group, state: &state)

            for planIndex in plan.items.indices {
                try Task.checkCancellation()
                try await processItem(
                    plan.items[planIndex], at: planIndex, run: run, group: &group, state: &state
                )
                try emitProgressIfNeeded(for: plan, state: &state)
            }
        }
    }

    func processItem(
        _ item: WorkspaceSearchCandidatePlanItem,
        at planIndex: Int,
        run: WindowedRun,
        group: inout ThrowingTaskGroup<SearchWorkerOutcome, any Error>,
        state: inout SearchExecutionState
    ) async throws {
        switch item {
        case .ignored:
            state.completedFileCount += 1
        case let .skipped(_, skipped):
            try recordSkipped(skipped, state: &state)
            state.completedFileCount += 1
        case .candidate:
            let outcome = try await nextOutcome(for: planIndex, run: run, group: &group, state: &state)
            state.recordDiskRead(outcome.diskReadByteCount)
            try processPayload(outcome.payload, config: run.config, state: &state)
            state.completedFileCount += 1
        }
    }

    func nextOutcome(
        for planIndex: Int,
        run: WindowedRun,
        group: inout ThrowingTaskGroup<SearchWorkerOutcome, any Error>,
        state: inout SearchExecutionState
    ) async throws -> SearchWorkerOutcome {
        while state.buffered[planIndex] == nil {
            guard let outcome = try await group.next() else { throw WorkspaceSearchPipelineInvariantError() }
            try Task.checkCancellation()
            state.inFlight -= 1
            state.buffered[outcome.planIndex] = outcome
            state.receivedOutcomes += 1
            state.recordWindowMaximums()
            try failureInjector.checkpoint(.afterReadOutcome(state.receivedOutcomes))
            try schedule(run: run, group: &group, state: &state)
        }
        guard let outcome = state.buffered.removeValue(forKey: planIndex) else {
            throw WorkspaceSearchPipelineInvariantError()
        }
        try schedule(run: run, group: &group, state: &state)
        return outcome
    }

    func schedule(
        run: WindowedRun,
        group: inout ThrowingTaskGroup<SearchWorkerOutcome, any Error>,
        state: inout SearchExecutionState
    ) throws {
        while state.nextCandidate < run.candidates.count, state.outstandingCount < run.config.concurrencyLimit {
            try Task.checkCancellation()
            let (planIndex, candidate) = run.candidates[state.nextCandidate]
            let config = run.config
            group.addTask { try await config.readAndMatch(candidate: candidate, at: planIndex) }
            state.nextCandidate += 1
            state.inFlight += 1
            state.maximumConcurrent = max(state.maximumConcurrent, state.inFlight)
            state.recordWindowMaximums()
        }
    }

    func processPayload(
        _ payload: SearchWorkerPayload,
        config: SearchRunConfig,
        state: inout SearchExecutionState
    ) throws {
        switch payload {
        case let .skipped(skipped):
            try recordSkipped(skipped, state: &state)
        case .noMatch:
            state.searchedFileCount += 1
        case let .matched(relativePath, discovered, fingerprint, fileAuthority):
            state.searchedFileCount += 1
            guard state.matching else { return }
            let matched = MatchedFileData(
                relativePath: relativePath, discovered: discovered, fileAuthority: fileAuthority
            )
            try emitMatches(
                matched,
                fingerprint: { fingerprint ?? WorkspaceSearchContentFingerprint(text: "") },
                config: config,
                state: &state
            )
        case let .deferredText(text, relativePath, fileAuthority):
            state.searchedFileCount += 1
            guard state.matching else { return }
            try Task.checkCancellation()
            try failureInjector.checkpoint(.beforeMatching(relativePath))
            let discovered = TextSearchEngine.matches(
                in: text, query: request.query, limit: config.perFileMatcherLimit
            )
            try Task.checkCancellation()
            let matched = MatchedFileData(
                relativePath: relativePath, discovered: discovered, fileAuthority: fileAuthority
            )
            try emitMatches(
                matched,
                fingerprint: { WorkspaceSearchContentFingerprint(text: text) },
                config: config,
                state: &state
            )
        }
    }

    func emitMatches(
        _ matched: MatchedFileData,
        fingerprint: () -> WorkspaceSearchContentFingerprint,
        config: SearchRunConfig,
        state: inout SearchExecutionState
    ) throws {
        let perFileLimit = max(0, request.limits.maximumMatchesPerFile)
        let fileMatches = Array(matched.discovered.prefix(perFileLimit))
        let isPerFileTruncated = matched.discovered.count > fileMatches.count
        let remaining = max(0, config.globalMatchLimit - state.totalEmittedMatchCount)
        let emitted = Array(fileMatches.prefix(remaining))
        let globalOverflow = fileMatches.count > emitted.count

        if isPerFileTruncated, !emitted.isEmpty || remaining > 0 {
            state.truncatedFilePaths.append(matched.relativePath)
        }
        if !emitted.isEmpty {
            try yield(.fileResult(
                context,
                WorkspaceSearchFileResult(
                    relativePath: matched.relativePath,
                    contentFingerprint: fingerprint(),
                    matches: emitted,
                    isTruncated: isPerFileTruncated || globalOverflow,
                    fileAuthority: matched.fileAuthority
                )
            ))
            state.totalEmittedMatchCount += emitted.count
        }
        if globalOverflow {
            state.isGloballyTruncated = true
            state.matching = false
            config.accountingOnly.set()
        }
    }

    func recordSkipped(_ skipped: WorkspaceSearchSkippedFile, state: inout SearchExecutionState) throws {
        state.skippedFileCount += 1
        guard state.skippedFiles.count < request.limits.maximumReportedSkippedFiles else { return }
        state.skippedFiles.append(skipped)
        try yield(.skippedFile(context, skipped))
    }

    func emitProgressIfNeeded(
        for plan: WorkspaceSearchCandidatePlan,
        state: inout SearchExecutionState,
        forceFinal: Bool = false
    ) throws {
        let completed = state.completedFileCount
        guard state.lastProgressCompleted != completed else { return }
        let maxEvents = request.limits.maximumProgressEvents
        if forceFinal {
            guard state.progressEventCount < maxEvents else { return }
        } else {
            let total = plan.candidateFileCount
            guard total > 0 else { return }
            let stride = (total / maxEvents) + (total.isMultiple(of: maxEvents) ? 0 : 1)
            guard completed == total || completed.isMultiple(of: stride) else { return }
        }
        try yield(.progress(
            context,
            WorkspaceSearchProgress(completedFileCount: completed, candidateFileCount: plan.candidateFileCount)
        ))
        state.progressEventCount += 1
        state.lastProgressCompleted = completed
    }

    func validationError(for query: TextSearchQuery) -> WorkspaceSearchValidationError? {
        if query.pattern.isEmpty { return .emptyQuery }
        if query.pattern.contains(where: \.isNewline) { return .newlineInQuery }
        if query.pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            return .overlongQuery(maximumUTF16Length: TextSearchEngine.maximumPatternUTF16Length)
        }
        return nil
    }

    func yield(_ event: WorkspaceSearchEvent) throws {
        try Task.checkCancellation()
        if case .terminated = continuation.yield(event) { throw WorkspaceSearchPipelineInvariantError() }
        try Task.checkCancellation()
    }
}
