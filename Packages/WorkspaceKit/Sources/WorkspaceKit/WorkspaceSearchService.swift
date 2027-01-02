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
    private let usesFastRead: Bool

    public init(reader: any WorkspaceSearchFileReading = WorkspaceSearchDiskFileReader()) {
        (self.reader, checkpointHook) = (reader, nil)
        usesFastRead = (reader as? WorkspaceSearchDiskFileReader)?.supportsFastRead == true
    }

    init(reader: any WorkspaceSearchFileReading, failurePoint: WorkspaceSearchPipelineFailurePoint) {
        (self.reader, usesFastRead) = (reader, false)
        checkpointHook = { if $0 == failurePoint { throw WorkspaceSearchInjectedProducerError() } }
    }

    init(
        reader: any WorkspaceSearchFileReading,
        checkpointHandler: @escaping @Sendable (WorkspaceSearchPipelineFailurePoint) -> Void
    ) {
        (self.reader, usesFastRead, checkpointHook) = (reader, false, { checkpointHandler($0) })
    }

    /// Starts a search producer. Early termination requires explicitly cancelling the Task
    /// consuming this stream; breaking or abandoning iteration alone is not a cancellation
    /// contract. Cancelling that Task stops all in-flight reads and suppresses terminal events.
    public func events(for request: WorkspaceSearchRequest) -> AsyncStream<WorkspaceSearchEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            // This is the single controlled stream producer. Read work stays structured inside
            // the pipeline task group; no detached matching tasks are created.
            let producer = Task(priority: .utility) {
                let access = SecurityScopedAccess.startAccessing(request.rootAuthority.securityScopedURL)
                defer {
                    access.stop()
                    continuation.finish()
                }
                let ctx = WorkspaceSearchContext(
                    rootIdentity: request.rootIdentity,
                    workspaceGeneration: request.workspaceGeneration, queryGeneration: request.queryGeneration
                )
                do {
                    var pipe = WorkspaceSearchPipeline(
                        request: request, ctx: ctx, reader: reader,
                        continuation: continuation, checkpointHook: checkpointHook, usesFastRead: usesFastRead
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
    let usesFastRead: Bool

    private var matching = true, globalTrunc = false
    private var completed = 0, progressEvents = 0, searched = 0, totalMatches = 0, diskReads = 0, diskBytes = 0,
                skippedCount = 0
    private var lastProgress: Int?
    private var skippedFiles: [WorkspaceSearchSkippedFile] = []
    private var truncatedPaths: [String] = []

    init(
        request: WorkspaceSearchRequest, ctx: WorkspaceSearchContext, reader: any WorkspaceSearchFileReading,
        continuation: AsyncStream<WorkspaceSearchEvent>.Continuation,
        checkpointHook: (@Sendable (WorkspaceSearchPipelineFailurePoint) throws -> Void)?, usesFastRead: Bool
    ) {
        (self.request, self.ctx, self.reader, self.continuation) = (request, ctx, reader, continuation)
        (self.checkpointHook, self.usesFastRead) = (checkpointHook, usesFastRead)
    }

    mutating func run() async throws {
        if request.query.pattern.isEmpty {
            try yield(.validationFailure(ctx, .emptyQuery))
            return
        }
        if request.query.pattern
            .contains(where: \.isNewline)
        {
            try yield(.validationFailure(ctx, .newlineInQuery))
            return
        }
        if request.query.pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            try yield(.validationFailure(
                ctx,
                .overlongQuery(maximumUTF16Length: TextSearchEngine.maximumPatternUTF16Length)
            ))
            return
        }
        let plan = try await WorkspaceSearchCandidatePlanner.makePlan(request: request, reader: reader)
        try checkpointHook?(.afterPlanning)
        try await execute(plan: plan)
    }

    private mutating func execute(plan: WorkspaceSearchCandidatePlan) async throws {
        let candidates: [(Int, WorkspaceSearchCandidate)] = plan.items.enumerated().compactMap { idx, item in
            if case let .candidate(_, cand) = item { (idx, cand) } else { nil }
        }
        let perFileLimit = max(0, request.limits.maximumMatchesPerFile)
        let cfg = SearchRunConfig(
            request: request, reader: reader, usesFastRead: usesFastRead,
            prefilter: RawUTF8Prefilter(query: request.query),
            accountingOnly: OSAllocatedUnfairLock(initialState: false),
            runInWorker: checkpointHook == nil,
            perFileLimit: perFileLimit < Int.max ? max(1, perFileLimit + 1) : Int.max,
            fileSizeLimit: max(0, request.limits.maximumFileSizeBytes)
        )
        let batched = usesFastRead && cfg.runInWorker && candidates.count >= 64
        let workers = max(1, min(candidates.count, request.limits.maximumConcurrentReads))
        let batchSize = batched ? max(16, min(128, (candidates.count + workers * 4 - 1) / (workers * 4))) : 1
        let batches = stride(from: 0, to: candidates.count, by: batchSize)
            .map { candidates[$0 ..< min($0 + batchSize, candidates.count)] }

        var sched = Scheduler(batches: batches, workers: workers, cfg: cfg, hook: checkpointHook)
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
                    if let bytes = out.diskBytes {
                        diskReads += 1
                        diskBytes += bytes
                    }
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
        let overflow = emitted.count == remaining && hits.count > emitted.count
        if perFileTrunc { truncatedPaths.append(path) }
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

    /// Reads batches of files concurrently and hands out their outcomes in plan order. Batches that are being
    /// read and finished ones that wait for an earlier batch share one window of `workers`.
    private struct Scheduler {
        let batches: [ArraySlice<(Int, WorkspaceSearchCandidate)>]
        let workers: Int
        let cfg: SearchRunConfig
        let hook: (@Sendable (WorkspaceSearchPipelineFailurePoint) throws -> Void)?
        var nextBatch = 0, inFlight = 0, nextExpected = 0, received = 0
        var maxConcurrent = 0, maxBuffered = 0, maxOutstanding = 0
        var finished: [Int: [SearchOutcome]] = [:]
        /// The batch being consumed, last outcome first, so that each is released once taken.
        var current: [SearchOutcome] = []

        mutating func enqueue(_ group: inout ThrowingTaskGroup<(Int, [SearchOutcome]), any Error>) throws {
            while nextBatch < batches.count, inFlight + finished.count < workers {
                try Task.checkCancellation()
                let index = nextBatch, batch = batches[index], cfg = cfg
                group.addTask { try await (index, cfg.readAndMatch(batch)) }
                (nextBatch, inFlight) = (nextBatch + 1, inFlight + 1)
                maxConcurrent = max(maxConcurrent, inFlight)
                maxOutstanding = max(maxOutstanding, inFlight + finished.count)
            }
        }

        mutating func next(for idx: Int,
                           group: inout ThrowingTaskGroup<(Int, [SearchOutcome]), any Error>) async throws
            -> SearchOutcome
        {
            while current.isEmpty {
                if let batch = finished.removeValue(forKey: nextExpected) {
                    (current, nextExpected) = (batch.reversed(), nextExpected + 1)
                    try enqueue(&group)
                    continue
                }
                guard let (index, outcomes) = try await group.next()
                else { throw WorkspaceSearchPipelineInvariantError() }
                try Task.checkCancellation()
                finished[index] = outcomes
                (inFlight, received) = (inFlight - 1, received + 1)
                maxBuffered = max(maxBuffered, finished.count)
                try hook?(.afterReadOutcome(received))
            }
            guard let out = current.popLast(), out.index == idx else { throw WorkspaceSearchPipelineInvariantError() }
            return out
        }
    }
}
