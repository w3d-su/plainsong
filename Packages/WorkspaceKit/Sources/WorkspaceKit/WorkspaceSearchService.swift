import Foundation
import MarkdownCore

enum WorkspaceSearchPipelineFailurePoint: Equatable, Sendable {
    case afterPlanning
    case afterReadOutcome(Int)
    case beforeMatching(String)
}

struct WorkspaceSearchPipelineFailureInjector: Sendable {
    static let disabled = WorkspaceSearchPipelineFailureInjector(failurePoint: nil)

    let failurePoint: WorkspaceSearchPipelineFailurePoint?
    let checkpointHandler: (@Sendable (WorkspaceSearchPipelineFailurePoint) -> Void)?

    var isDisabled: Bool {
        failurePoint == nil && checkpointHandler == nil
    }

    init(
        failurePoint: WorkspaceSearchPipelineFailurePoint?,
        checkpointHandler: (@Sendable (WorkspaceSearchPipelineFailurePoint) -> Void)? = nil
    ) {
        self.failurePoint = failurePoint
        self.checkpointHandler = checkpointHandler
    }

    func checkpoint(_ checkpoint: WorkspaceSearchPipelineFailurePoint) throws {
        checkpointHandler?(checkpoint)
        guard failurePoint == checkpoint else { return }
        throw WorkspaceSearchInjectedProducerError()
    }
}

private struct WorkspaceSearchInjectedProducerError: Error {}
private struct WorkspaceSearchPipelineInvariantError: Error {}

/// Cancellable, deterministic orchestration for MarkdownCore workspace text search.
public struct WorkspaceSearchService: Sendable {
    private let reader: any WorkspaceSearchFileReading
    private let failureInjector: WorkspaceSearchPipelineFailureInjector
    private let cache: WorkspaceSearchCache?

    public init(reader: any WorkspaceSearchFileReading = WorkspaceSearchDiskFileReader()) {
        self.reader = reader
        failureInjector = .disabled
        cache = (reader as? WorkspaceSearchDiskFileReader)?.supportsFastCache == true ? WorkspaceSearchCache() : nil
    }

    init(reader: any WorkspaceSearchFileReading, failurePoint: WorkspaceSearchPipelineFailurePoint) {
        self.reader = reader
        failureInjector = WorkspaceSearchPipelineFailureInjector(failurePoint: failurePoint)
        cache = nil
    }

    init(
        reader: any WorkspaceSearchFileReading,
        checkpointHandler: @escaping @Sendable (WorkspaceSearchPipelineFailurePoint) -> Void
    ) {
        self.reader = reader
        failureInjector = WorkspaceSearchPipelineFailureInjector(
            failurePoint: nil,
            checkpointHandler: checkpointHandler
        )
        cache = nil
    }

    public func events(for request: WorkspaceSearchRequest) -> AsyncStream<WorkspaceSearchEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let producer = Task(priority: .utility) {
                let access = SecurityScopedAccess.startAccessing(request.rootAuthority.securityScopedURL)
                defer {
                    access.stop()
                    continuation.finish()
                }
                do {
                    try await WorkspaceSearchPipeline(
                        request: request,
                        reader: reader,
                        continuation: continuation,
                        failureInjector: failureInjector,
                        cache: cache
                    ).run()
                } catch {
                    guard !Task.isCancelled else { return }
                    continuation.yield(.failed(
                        WorkspaceSearchContext(
                            rootIdentity: request.rootIdentity,
                            workspaceGeneration: request.workspaceGeneration,
                            queryGeneration: request.queryGeneration
                        ),
                        .unexpectedProducerFailure
                    ))
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }
}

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

    /// Runs batched parallel worker tasks when using the production disk reader without
    /// fault-injection hooks, amortizing Swift Task creation and actor-hop overhead across chunks.
    private func executeBatched(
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

        var nextBatch = 0
        var inFlightBatches = 0
        var bufferedBatches: [Int: [SearchWorkerOutcome]] = [:]
        var readyOutcomes: [Int: SearchWorkerOutcome] = [:]

        try await withThrowingTaskGroup(of: (Int, [SearchWorkerOutcome]).self) { group in
            defer { group.cancelAll() }
            func enqueueBatches() throws {
                while nextBatch < batches.count, inFlightBatches < workerCount {
                    try Task.checkCancellation()
                    let batchIndex = nextBatch
                    let slice = batches[batchIndex]
                    group.addTask {
                        var results: [SearchWorkerOutcome] = []
                        results.reserveCapacity(slice.count)
                        for (planIndex, candidate) in slice {
                            try Task.checkCancellation()
                            results.append(try await config.readAndMatch(candidate: candidate, at: planIndex))
                        }
                        return (batchIndex, results)
                    }
                    nextBatch += 1
                    inFlightBatches += 1
                    state.maximumConcurrent = max(state.maximumConcurrent, inFlightBatches)
                    state.maximumOutstanding = max(state.maximumOutstanding, inFlightBatches)
                }
            }
            try enqueueBatches()

            var nextExpectedBatch = 0
            for planIndex in plan.items.indices {
                try Task.checkCancellation()
                switch plan.items[planIndex] {
                case .ignored:
                    state.completedFileCount += 1
                case let .skipped(_, skipped):
                    try recordSkipped(skipped, state: &state)
                    state.completedFileCount += 1
                case .candidate:
                    while readyOutcomes[planIndex] == nil {
                        if let batch = bufferedBatches.removeValue(forKey: nextExpectedBatch) {
                            for outcome in batch { readyOutcomes[outcome.planIndex] = outcome }
                            nextExpectedBatch += 1
                            continue
                        }
                        guard let (batchIndex, outcomes) = try await group.next() else {
                            throw WorkspaceSearchPipelineInvariantError()
                        }
                        inFlightBatches -= 1
                        bufferedBatches[batchIndex] = outcomes
                        try enqueueBatches()
                    }
                    guard let outcome = readyOutcomes.removeValue(forKey: planIndex) else {
                        throw WorkspaceSearchPipelineInvariantError()
                    }
                    state.recordDiskRead(outcome.diskReadByteCount)
                    try processPayload(outcome.payload, config: config, state: &state)
                    state.completedFileCount += 1
                }
                try emitProgressIfNeeded(for: plan, state: &state)
            }
        }
    }

    private func executeWindowed(
        plan: WorkspaceSearchCandidatePlan,
        candidates: [(Int, WorkspaceSearchCandidate)],
        config: SearchRunConfig,
        state: inout SearchExecutionState
    ) async throws {
        try await withThrowingTaskGroup(of: SearchWorkerOutcome.self) { group in
            defer {
                group.cancelAll()
                state.buffered.removeAll(keepingCapacity: false)
            }
            try schedule(candidates, config: config, group: &group, state: &state)

            for planIndex in plan.items.indices {
                try Task.checkCancellation()
                try await processItem(
                    plan.items[planIndex],
                    at: planIndex,
                    candidates: candidates,
                    config: config,
                    group: &group,
                    state: &state
                )
                try emitProgressIfNeeded(for: plan, state: &state)
            }
        }
    }

    private func processItem(
        _ item: WorkspaceSearchCandidatePlanItem,
        at planIndex: Int,
        candidates: [(Int, WorkspaceSearchCandidate)],
        config: SearchRunConfig,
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
            let outcome = try await nextOutcome(
                for: planIndex,
                candidates: candidates,
                config: config,
                group: &group,
                state: &state
            )
            state.recordDiskRead(outcome.diskReadByteCount)
            try processPayload(outcome.payload, config: config, state: &state)
            state.completedFileCount += 1
        }
    }

    private func nextOutcome(
        for planIndex: Int,
        candidates: [(Int, WorkspaceSearchCandidate)],
        config: SearchRunConfig,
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
            try schedule(candidates, config: config, group: &group, state: &state)
        }
        guard let outcome = state.buffered.removeValue(forKey: planIndex) else {
            throw WorkspaceSearchPipelineInvariantError()
        }
        try schedule(candidates, config: config, group: &group, state: &state)
        return outcome
    }

    private func schedule(
        _ candidates: [(Int, WorkspaceSearchCandidate)],
        config: SearchRunConfig,
        group: inout ThrowingTaskGroup<SearchWorkerOutcome, any Error>,
        state: inout SearchExecutionState
    ) throws {
        while state.nextCandidate < candidates.count, state.outstandingCount < config.concurrencyLimit {
            try Task.checkCancellation()
            let (planIndex, candidate) = candidates[state.nextCandidate]
            group.addTask { try await config.readAndMatch(candidate: candidate, at: planIndex) }
            state.nextCandidate += 1
            state.inFlight += 1
            state.maximumConcurrent = max(state.maximumConcurrent, state.inFlight)
            state.recordWindowMaximums()
        }
    }

    private func processPayload(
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
            try emitMatches(
                discovered: discovered,
                relativePath: relativePath,
                fingerprint: { fingerprint ?? WorkspaceSearchContentFingerprint(text: "") },
                fileAuthority: fileAuthority,
                config: config,
                state: &state
            )
        case let .deferredText(text, relativePath, fileAuthority):
            state.searchedFileCount += 1
            guard state.matching else { return }
            try Task.checkCancellation()
            try failureInjector.checkpoint(.beforeMatching(relativePath))
            let discovered = TextSearchEngine.matches(
                in: text,
                query: request.query,
                limit: config.perFileMatcherLimit
            )
            try Task.checkCancellation()
            try emitMatches(
                discovered: discovered,
                relativePath: relativePath,
                fingerprint: { WorkspaceSearchContentFingerprint(text: text) },
                fileAuthority: fileAuthority,
                config: config,
                state: &state
            )
        }
    }

    private func emitMatches(
        discovered: [TextSearchMatch],
        relativePath: String,
        fingerprint: () -> WorkspaceSearchContentFingerprint,
        fileAuthority: WorkspaceSearchFileAuthority?,
        config: SearchRunConfig,
        state: inout SearchExecutionState
    ) throws {
        let perFileLimit = max(0, request.limits.maximumMatchesPerFile)
        let fileMatches = Array(discovered.prefix(perFileLimit))
        let isPerFileTruncated = discovered.count > fileMatches.count
        let remaining = max(0, config.globalMatchLimit - state.totalEmittedMatchCount)
        let emitted = Array(fileMatches.prefix(remaining))
        let globalOverflow = fileMatches.count > emitted.count

        if isPerFileTruncated, !emitted.isEmpty || remaining > 0 {
            state.truncatedFilePaths.append(relativePath)
        }
        if !emitted.isEmpty {
            try yield(.fileResult(
                context,
                WorkspaceSearchFileResult(
                    relativePath: relativePath,
                    contentFingerprint: fingerprint(),
                    matches: emitted,
                    isTruncated: isPerFileTruncated || globalOverflow,
                    fileAuthority: fileAuthority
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

    private func recordSkipped(_ skipped: WorkspaceSearchSkippedFile, state: inout SearchExecutionState) throws {
        state.skippedFileCount += 1
        guard state.skippedFiles.count < request.limits.maximumReportedSkippedFiles else { return }
        state.skippedFiles.append(skipped)
        try yield(.skippedFile(context, skipped))
    }

    private func emitProgressIfNeeded(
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

    private func validationError(for query: TextSearchQuery) -> WorkspaceSearchValidationError? {
        if query.pattern.isEmpty { return .emptyQuery }
        if query.pattern.contains(where: \.isNewline) { return .newlineInQuery }
        if query.pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            return .overlongQuery(maximumUTF16Length: TextSearchEngine.maximumPatternUTF16Length)
        }
        return nil
    }

    private func yield(_ event: WorkspaceSearchEvent) throws {
        try Task.checkCancellation()
        if case .terminated = continuation.yield(event) { throw WorkspaceSearchPipelineInvariantError() }
        try Task.checkCancellation()
    }
}

private struct SearchExecutionState {
    var matching = true
    var nextCandidate = 0
    var inFlight = 0
    var maximumConcurrent = 0
    var maximumBuffered = 0
    var maximumOutstanding = 0
    var buffered: [Int: SearchWorkerOutcome] = [:]
    var receivedOutcomes = 0
    var completedFileCount = 0
    var progressEventCount = 0
    var lastProgressCompleted: Int?
    var searchedFileCount = 0
    var totalEmittedMatchCount = 0
    var diskReadCount = 0
    var diskReadByteCount = 0
    var skippedFileCount = 0
    var skippedFiles: [WorkspaceSearchSkippedFile] = []
    var truncatedFilePaths: [String] = []
    var isGloballyTruncated = false

    var outstandingCount: Int {
        inFlight + buffered.count
    }

    mutating func recordWindowMaximums() {
        maximumBuffered = max(maximumBuffered, buffered.count)
        maximumOutstanding = max(maximumOutstanding, outstandingCount)
    }

    mutating func recordDiskRead(_ byteCount: Int?) {
        guard let byteCount else { return }
        diskReadCount += 1
        diskReadByteCount += byteCount
    }

    func summary(for plan: WorkspaceSearchCandidatePlan) -> WorkspaceSearchSummary {
        WorkspaceSearchSummary(
            candidateFileCount: plan.candidateFileCount,
            searchedFileCount: searchedFileCount,
            skippedFileCount: skippedFileCount,
            ignoredFileCount: plan.ignoredFileCount,
            totalEmittedMatchCount: totalEmittedMatchCount,
            truncatedFilePaths: truncatedFilePaths,
            isGloballyTruncated: isGloballyTruncated,
            skippedFiles: skippedFiles,
            omittedSkippedFileCount: skippedFileCount - skippedFiles.count,
            readInstrumentation: WorkspaceSearchReadInstrumentation(
                diskReadCount: diskReadCount,
                diskReadByteCount: diskReadByteCount,
                maximumConcurrentReads: maximumConcurrent,
                maximumBufferedReadCount: maximumBuffered,
                maximumOutstandingReadCount: maximumOutstanding
            )
        )
    }
}
