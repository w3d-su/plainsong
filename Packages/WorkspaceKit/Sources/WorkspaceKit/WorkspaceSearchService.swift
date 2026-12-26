import Foundation
import MarkdownCore
import os

enum WorkspaceSearchPipelineFailurePoint: Equatable, Sendable {
    case afterPlanning, afterReadOutcome(Int), beforeMatching(String)
}

struct WorkspaceSearchInjectedProducerError: Error {}
struct WorkspaceSearchPipelineInvariantError: Error {}

enum SearchPayload: Sendable {
    case skipped(String, WorkspaceSearchSkipReason), noMatch
    case matched(String, [TextSearchMatch], WorkspaceSearchContentFingerprint?, WorkspaceSearchFileAuthority?)
    case deferred(String, String, WorkspaceSearchFileAuthority?)
}

struct SearchOutcome: Sendable {
    let index: Int
    let payload: SearchPayload
    let diskBytes: Int?
}

/// Cancellable, deterministic orchestration for MarkdownCore workspace text search.
public struct WorkspaceSearchService: Sendable {
    private let reader: any WorkspaceSearchFileReading
    private let checkpointHook: (@Sendable (WorkspaceSearchPipelineFailurePoint) throws -> Void)?
    private let cache: WorkspaceSearchCache?

    public init(reader: any WorkspaceSearchFileReading = WorkspaceSearchDiskFileReader()) {
        (self.reader, checkpointHook) = (reader, nil)
        cache = (reader as? WorkspaceSearchDiskFileReader)?.supportsFastCache == true ? WorkspaceSearchCache() : nil
    }

    init(reader: any WorkspaceSearchFileReading, failurePoint: WorkspaceSearchPipelineFailurePoint) {
        (self.reader, cache) = (reader, nil)
        checkpointHook = { if $0 == failurePoint { throw WorkspaceSearchInjectedProducerError() } }
    }

    init(
        reader: any WorkspaceSearchFileReading,
        checkpointHandler: @escaping @Sendable (WorkspaceSearchPipelineFailurePoint) -> Void
    ) {
        (self.reader, cache, checkpointHook) = (reader, nil, { checkpointHandler($0) })
    }

    public func events(for request: WorkspaceSearchRequest) -> AsyncStream<WorkspaceSearchEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let producer = Task(priority: .utility) {
                let access = SecurityScopedAccess.startAccessing(request.rootAuthority.securityScopedURL)
                defer { access.stop(); continuation.finish() }
                let ctx = WorkspaceSearchContext(
                    rootIdentity: request.rootIdentity,
                    workspaceGeneration: request.workspaceGeneration, queryGeneration: request.queryGeneration
                )
                do {
                    var pipe = WorkspaceSearchPipeline(
                        request: request, ctx: ctx, reader: reader,
                        continuation: continuation, checkpointHook: checkpointHook, cache: cache
                    )
                    try await pipe.run()
                } catch {
                    if !Task.isCancelled { continuation.yield(.failed(ctx, .unexpectedProducerFailure)) }
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }
}

private struct WorkspaceSearchPipeline {
    let request: WorkspaceSearchRequest
    let ctx: WorkspaceSearchContext
    let reader: any WorkspaceSearchFileReading
    let continuation: AsyncStream<WorkspaceSearchEvent>.Continuation
    let checkpointHook: (@Sendable (WorkspaceSearchPipelineFailurePoint) throws -> Void)?
    let cache: WorkspaceSearchCache?

    private var matching = true, globalTrunc = false
    private var completed = 0, progressEvents = 0, searched = 0, totalMatches = 0, diskReads = 0, diskBytes = 0,
                skippedCount = 0
    private var lastProgress: Int?
    private var skippedFiles: [WorkspaceSearchSkippedFile] = []
    private var truncatedPaths: [String] = []

    mutating func run() async throws {
        if request.query.pattern.isEmpty { try yield(.validationFailure(ctx, .emptyQuery)); return }
        if request.query.pattern
            .contains(where: \.isNewline) { try yield(.validationFailure(ctx, .newlineInQuery)); return }
        if request.query.pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            try yield(.validationFailure(
                ctx,
                .overlongQuery(maximumUTF16Length: TextSearchEngine.maximumPatternUTF16Length)
            ))
            return
        }
        let planKey = cache.map { _ in WorkspaceSearchCache.makeKey(for: request) }
        let basePlan: WorkspaceSearchCandidatePlan
        if let cache, let planKey, let hit = cache.lookupPlan(planKey) {
            basePlan = hit
        } else {
            basePlan = try await WorkspaceSearchCandidatePlanner.makeBasePlan(
                snapshot: request.snapshot, rootAuthority: request.rootAuthority, limits: request.limits, reader: reader
            )
            if let cache, let planKey { cache.storePlan(basePlan, for: planKey) }
        }
        let plan = WorkspaceSearchCandidatePlanner.bindOverlays(request.dirtyOverlays, to: basePlan)
        try checkpointHook?(.afterPlanning)
        try await execute(plan: plan, planKey: planKey)
    }

    private mutating func execute(
        plan: WorkspaceSearchCandidatePlan,
        planKey: WorkspaceSearchCache.PlanKey?
    ) async throws {
        let candidates: [(Int, WorkspaceSearchCandidate)] = plan.items.enumerated().compactMap { idx, item in
            if case let .candidate(_, cand) = item { (idx, cand) } else { nil }
        }
        let perFileLimit = max(0, request.limits.maximumMatchesPerFile)
        let concurrency = max(1, request.limits.maximumConcurrentReads)
        let cfg = SearchRunConfig(
            request: request, reader: reader, cache: cache, planKey: planKey,
            prefilter: RawUTF8Prefilter(query: request.query),
            accountingOnly: OSAllocatedUnfairLock(initialState: false),
            runInWorker: checkpointHook == nil,
            perFileLimit: perFileLimit < Int.max ? max(1, perFileLimit + 1) : Int.max,
            fileSizeLimit: max(0, request.limits.maximumFileSizeBytes)
        )
        let batched = cache != nil && cfg.runInWorker && candidates.count >= 64
        let workers = batched ? min(candidates.count, concurrency) : concurrency
        let batchSize = batched ? max(16, min(128, (candidates.count + workers * 4 - 1) / (workers * 4))) : 1
        let batches = stride(from: 0, to: candidates.count, by: batchSize)
            .map { candidates[$0 ..< min($0 + batchSize, candidates.count)] }

        var sched = Scheduler(batches: batches, workers: workers, batched: batched, cfg: cfg, hook: checkpointHook)
        try await withThrowingTaskGroup(of: (Int, [SearchOutcome]).self) { group in
            defer { group.cancelAll() }
            try sched.enqueue(&group)
            for idx in plan.items.indices {
                try Task.checkCancellation()
                switch plan.items[idx] {
                case .ignored: break
                case let .skipped(file): try recordSkipped(file)
                case .candidate:
                    let out = try await sched.next(for: idx, group: &group)
                    if let bytes = out.diskBytes { diskReads += 1; diskBytes += bytes }
                    try processPayload(out.payload, cfg: cfg)
                }
                completed += 1
                try emitProgress(plan: plan)
            }
        }
        try Task.checkCancellation()
        try emitProgress(plan: plan, forceFinal: true)
        try yield(.completed(ctx, WorkspaceSearchSummary(
            candidateFileCount: plan.candidateFileCount, searchedFileCount: searched, skippedFileCount: skippedCount,
            ignoredFileCount: plan.ignoredFileCount, totalEmittedMatchCount: totalMatches,
            truncatedFilePaths: truncatedPaths, isGloballyTruncated: globalTrunc, skippedFiles: skippedFiles,
            omittedSkippedFileCount: skippedCount - skippedFiles.count,
            readInstrumentation: .init(
                diskReadCount: diskReads, diskReadByteCount: diskBytes, maximumConcurrentReads: sched.maxConcurrent,
                maximumBufferedReadCount: sched.maxBuffered, maximumOutstandingReadCount: sched.maxOutstanding
            )
        )))
    }

    private mutating func processPayload(_ payload: SearchPayload, cfg: SearchRunConfig) throws {
        switch payload {
        case let .skipped(path, reason): try recordSkipped(.init(relativePath: path, reason: reason))
        case .noMatch: searched += 1
        case let .matched(path, hits, fp, auth):
            searched += 1
            guard matching else { return }
            try emitMatches(path: path, hits: hits, auth: auth, cfg: cfg) { fp ?? .init(text: "") }
        case let .deferred(text, path, auth):
            searched += 1
            guard matching else { return }
            try Task.checkCancellation()
            try checkpointHook?(.beforeMatching(path))
            let hits = TextSearchEngine.matches(in: text, query: request.query, limit: cfg.perFileLimit)
            try Task.checkCancellation()
            try emitMatches(path: path, hits: hits, auth: auth, cfg: cfg) { .init(text: text) }
        }
    }

    private mutating func emitMatches(
        path: String, hits: [TextSearchMatch], auth: WorkspaceSearchFileAuthority?,
        cfg: SearchRunConfig, fingerprint: () -> WorkspaceSearchContentFingerprint
    ) throws {
        let fileMatches = Array(hits.prefix(max(0, request.limits.maximumMatchesPerFile)))
        let perFileTrunc = hits.count > fileMatches.count
        let remaining = max(0, max(0, request.limits.maximumMatchesPerQuery) - totalMatches)
        let emitted = Array(fileMatches.prefix(remaining))
        let overflow = fileMatches.count > emitted.count
        if perFileTrunc, !emitted.isEmpty || remaining > 0 { truncatedPaths.append(path) }
        if !emitted.isEmpty {
            try yield(.fileResult(ctx, .init(
                relativePath: path, contentFingerprint: fingerprint(), matches: emitted,
                isTruncated: perFileTrunc || overflow, fileAuthority: auth
            )))
            totalMatches += emitted.count
        }
        if overflow {
            (globalTrunc, matching) = (true, false)
            cfg.accountingOnly.withLock { $0 = true }
        }
    }

    private mutating func recordSkipped(_ skipped: WorkspaceSearchSkippedFile) throws {
        skippedCount += 1
        guard skippedFiles.count < request.limits.maximumReportedSkippedFiles else { return }
        skippedFiles.append(skipped)
        try yield(.skippedFile(ctx, skipped))
    }

    private mutating func emitProgress(plan: WorkspaceSearchCandidatePlan, forceFinal: Bool = false) throws {
        guard lastProgress != completed else { return }
        let maxEvents = request.limits.maximumProgressEvents
        if forceFinal {
            guard progressEvents < maxEvents else { return }
        } else {
            let total = plan.candidateFileCount
            guard total > 0 else { return }
            let stride = (total / maxEvents) + (total.isMultiple(of: maxEvents) ? 0 : 1)
            guard completed == total || completed.isMultiple(of: stride) else { return }
        }
        try yield(.progress(ctx, .init(completedFileCount: completed, candidateFileCount: plan.candidateFileCount)))
        (progressEvents, lastProgress) = (progressEvents + 1, completed)
    }

    private func yield(_ event: WorkspaceSearchEvent) throws {
        try Task.checkCancellation()
        if case .terminated = continuation.yield(event) { throw WorkspaceSearchPipelineInvariantError() }
        try Task.checkCancellation()
    }

    private struct Scheduler {
        let batches: [ArraySlice<(Int, WorkspaceSearchCandidate)>]
        let workers: Int
        let batched: Bool
        let cfg: SearchRunConfig
        let hook: (@Sendable (WorkspaceSearchPipelineFailurePoint) throws -> Void)?
        var nextBatch = 0, inFlight = 0, nextExpected = 0, received = 0
        var maxConcurrent = 0, maxBuffered = 0, maxOutstanding = 0
        var bufferedBatches: [Int: [SearchOutcome]] = [:]
        var ready: [Int: SearchOutcome] = [:]

        mutating func enqueue(_ group: inout ThrowingTaskGroup<(Int, [SearchOutcome]), any Error>) throws {
            while nextBatch < batches.count, (batched ? inFlight : inFlight + ready.count) < workers {
                try Task.checkCancellation()
                let batchIdx = nextBatch, slice = batches[batchIdx], cfg = cfg
                group.addTask {
                    var out: [SearchOutcome] = []
                    out.reserveCapacity(slice.count)
                    for (idx, cand) in slice {
                        try Task.checkCancellation()
                        try await out.append(cfg.readAndMatch(cand, at: idx))
                    }
                    return (batchIdx, out)
                }
                (nextBatch, inFlight) = (nextBatch + 1, inFlight + 1)
                maxConcurrent = max(maxConcurrent, inFlight)
                if !batched { maxBuffered = max(maxBuffered, ready.count) }
                maxOutstanding = max(maxOutstanding, batched ? inFlight : inFlight + ready.count)
            }
        }

        mutating func next(for idx: Int,
                           group: inout ThrowingTaskGroup<(Int, [SearchOutcome]), any Error>) async throws
            -> SearchOutcome
        {
            while ready[idx] == nil {
                if batched, let batch = bufferedBatches.removeValue(forKey: nextExpected) {
                    for item in batch {
                        ready[item.index] = item
                    }
                    nextExpected += 1
                    continue
                }
                guard let (batchIdx, outcomes) = try await group.next()
                else { throw WorkspaceSearchPipelineInvariantError() }
                try Task.checkCancellation()
                inFlight -= 1
                if batched {
                    bufferedBatches[batchIdx] = outcomes
                } else if let out = outcomes.first {
                    (ready[out.index], received) = (out, received + 1)
                    (maxBuffered, maxOutstanding) = (
                        max(maxBuffered, ready.count),
                        max(maxOutstanding, inFlight + ready.count)
                    )
                    try hook?(.afterReadOutcome(received))
                }
                try enqueue(&group)
            }
            guard let out = ready.removeValue(forKey: idx) else { throw WorkspaceSearchPipelineInvariantError() }
            if !batched { try enqueue(&group) }
            return out
        }
    }
}
