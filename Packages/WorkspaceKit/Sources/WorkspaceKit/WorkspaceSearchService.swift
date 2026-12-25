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

struct WorkspaceSearchInjectedProducerError: Error {}
struct WorkspaceSearchPipelineInvariantError: Error {}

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

final class SearchAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.withLock { flag = true }
    }

    var isSet: Bool {
        lock.withLock { flag }
    }
}

struct SearchWorkerOutcome: Sendable {
    let planIndex: Int
    let payload: SearchWorkerPayload
    let diskReadByteCount: Int?

    static func skipped(
        _ planIndex: Int,
        _ relativePath: String,
        _ reason: WorkspaceSearchSkipReason,
        diskBytes: Int?
    ) -> SearchWorkerOutcome {
        SearchWorkerOutcome(
            planIndex: planIndex,
            payload: .skipped(WorkspaceSearchSkippedFile(relativePath: relativePath, reason: reason)),
            diskReadByteCount: diskBytes
        )
    }

    static func noMatch(_ planIndex: Int, diskBytes: Int?) -> SearchWorkerOutcome {
        SearchWorkerOutcome(planIndex: planIndex, payload: .noMatch, diskReadByteCount: diskBytes)
    }
}

enum SearchWorkerPayload: Sendable {
    case skipped(WorkspaceSearchSkippedFile)
    case noMatch
    case matched(
        relativePath: String,
        matches: [TextSearchMatch],
        fingerprint: WorkspaceSearchContentFingerprint?,
        fileAuthority: WorkspaceSearchFileAuthority?
    )
    case deferredText(text: String, relativePath: String, fileAuthority: WorkspaceSearchFileAuthority?)
}

struct SearchBatchScheduler {
    let batches: [ArraySlice<(Int, WorkspaceSearchCandidate)>]
    let workerCount: Int
    let config: SearchRunConfig
    var nextBatch = 0
    var inFlightBatches = 0
    var nextExpectedBatch = 0
    var bufferedBatches: [Int: [SearchWorkerOutcome]] = [:]
    var readyOutcomes: [Int: SearchWorkerOutcome] = [:]

    mutating func enqueue(
        into group: inout ThrowingTaskGroup<(Int, [SearchWorkerOutcome]), any Error>,
        state: inout SearchExecutionState
    ) throws {
        while nextBatch < batches.count, inFlightBatches < workerCount {
            try Task.checkCancellation()
            let batchIndex = nextBatch
            let slice = batches[batchIndex]
            let config = config
            group.addTask {
                var results: [SearchWorkerOutcome] = []
                results.reserveCapacity(slice.count)
                for (planIndex, candidate) in slice {
                    try Task.checkCancellation()
                    try await results.append(config.readAndMatch(candidate: candidate, at: planIndex))
                }
                return (batchIndex, results)
            }
            nextBatch += 1
            inFlightBatches += 1
            state.maximumConcurrent = max(state.maximumConcurrent, inFlightBatches)
            state.maximumOutstanding = max(state.maximumOutstanding, inFlightBatches)
        }
    }

    mutating func nextOutcome(
        for planIndex: Int,
        group: inout ThrowingTaskGroup<(Int, [SearchWorkerOutcome]), any Error>,
        state: inout SearchExecutionState
    ) async throws -> SearchWorkerOutcome {
        while readyOutcomes[planIndex] == nil {
            if let batch = bufferedBatches.removeValue(forKey: nextExpectedBatch) {
                for outcome in batch {
                    readyOutcomes[outcome.planIndex] = outcome
                }
                nextExpectedBatch += 1
                continue
            }
            guard let (batchIndex, outcomes) = try await group.next() else {
                throw WorkspaceSearchPipelineInvariantError()
            }
            inFlightBatches -= 1
            bufferedBatches[batchIndex] = outcomes
            try enqueue(into: &group, state: &state)
        }
        guard let outcome = readyOutcomes.removeValue(forKey: planIndex) else {
            throw WorkspaceSearchPipelineInvariantError()
        }
        return outcome
    }
}

struct SearchExecutionState {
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
