import Darwin
import Foundation
import MarkdownCore

private struct WorkspaceSearchPipelineInvariantError: Error {}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var isSet: Bool { lock.withLock { flag } }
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

    private var globalMatchLimit: Int { max(0, request.limits.maximumMatchesPerQuery) }

    func run() async throws {
        if let validationError = validationError(for: request.query) {
            try yield(.validationFailure(context, validationError))
            return
        }

        let planKey = cache.map { _ in WorkspaceSearchCache.makeKey(for: request) }
        let plan: WorkspaceSearchCandidatePlan
        if let cache, let planKey, let cachedBase = cache.lookupPlan(for: planKey) {
            plan = WorkspaceSearchCandidatePlanner.bindOverlays(request.dirtyOverlays, to: cachedBase)
        } else {
            let basePlan = try await WorkspaceSearchCandidatePlanner.makeBasePlan(
                snapshot: request.snapshot,
                rootAuthority: request.rootAuthority,
                limits: request.limits,
                reader: reader
            )
            if let cache, let planKey { cache.storePlan(basePlan, for: planKey) }
            plan = WorkspaceSearchCandidatePlanner.bindOverlays(request.dirtyOverlays, to: basePlan)
        }
        try failureInjector.checkpoint(.afterPlanning)
        try await execute(plan: plan, planKey: planKey)
    }

    private func execute(plan: WorkspaceSearchCandidatePlan, planKey: WorkspaceSearchCache.PlanKey?) async throws {
        let candidates: [(Int, WorkspaceSearchCandidate)] = plan.items.enumerated().compactMap { index, item in
            guard case let .candidate(_, candidate) = item else { return nil }
            return (index, candidate)
        }
        let prefilter = RawUTF8Prefilter(query: request.query)
        let accountingOnly = AtomicFlag()
        let runMatchingInWorker = failureInjector.isDisabled
        let perFileMatcherLimit = matcherLimit(for: request.limits.maximumMatchesPerFile)
        var state = ExecutionState()

        try await withThrowingTaskGroup(of: WorkerOutcome.self) { group in
            defer {
                group.cancelAll()
                state.buffered.removeAll(keepingCapacity: false)
            }
            try schedule(
                candidates, planKey: planKey, prefilter: prefilter, accountingOnly: accountingOnly,
                runMatchingInWorker: runMatchingInWorker, perFileMatcherLimit: perFileMatcherLimit,
                group: &group, state: &state
            )

            for planIndex in plan.items.indices {
                try Task.checkCancellation()
                switch plan.items[planIndex] {
                case .ignored:
                    state.completedFileCount += 1
                case let .skipped(_, skipped):
                    try recordSkipped(skipped, state: &state)
                    state.completedFileCount += 1
                case .candidate:
                    let outcome = try await nextOutcome(
                        for: planIndex, candidates: candidates, planKey: planKey, prefilter: prefilter,
                        accountingOnly: accountingOnly, runMatchingInWorker: runMatchingInWorker,
                        perFileMatcherLimit: perFileMatcherLimit, group: &group, state: &state
                    )
                    state.recordDiskRead(outcome.diskReadByteCount)
                    try processPayload(outcome.payload, accountingOnly: accountingOnly, state: &state)
                    state.completedFileCount += 1
                }
                try emitProgressIfNeeded(for: plan, state: &state)
            }
        }

        try Task.checkCancellation()
        try emitProgressIfNeeded(for: plan, state: &state, forceFinal: true)
        try yield(.completed(context, state.summary(for: plan)))
    }

    private func nextOutcome(
        for planIndex: Int,
        candidates: [(Int, WorkspaceSearchCandidate)],
        planKey: WorkspaceSearchCache.PlanKey?,
        prefilter: RawUTF8Prefilter,
        accountingOnly: AtomicFlag,
        runMatchingInWorker: Bool,
        perFileMatcherLimit: Int,
        group: inout ThrowingTaskGroup<WorkerOutcome, any Error>,
        state: inout ExecutionState
    ) async throws -> WorkerOutcome {
        while state.buffered[planIndex] == nil {
            guard let outcome = try await group.next() else { throw WorkspaceSearchPipelineInvariantError() }
            try Task.checkCancellation()
            state.inFlight -= 1
            state.buffered[outcome.planIndex] = outcome
            state.receivedOutcomes += 1
            state.recordWindowMaximums()
            try failureInjector.checkpoint(.afterReadOutcome(state.receivedOutcomes))
            try schedule(
                candidates, planKey: planKey, prefilter: prefilter, accountingOnly: accountingOnly,
                runMatchingInWorker: runMatchingInWorker, perFileMatcherLimit: perFileMatcherLimit,
                group: &group, state: &state
            )
        }
        guard let outcome = state.buffered.removeValue(forKey: planIndex) else {
            throw WorkspaceSearchPipelineInvariantError()
        }
        try schedule(
            candidates, planKey: planKey, prefilter: prefilter, accountingOnly: accountingOnly,
            runMatchingInWorker: runMatchingInWorker, perFileMatcherLimit: perFileMatcherLimit,
            group: &group, state: &state
        )
        return outcome
    }

    private func schedule(
        _ candidates: [(Int, WorkspaceSearchCandidate)],
        planKey: WorkspaceSearchCache.PlanKey?,
        prefilter: RawUTF8Prefilter,
        accountingOnly: AtomicFlag,
        runMatchingInWorker: Bool,
        perFileMatcherLimit: Int,
        group: inout ThrowingTaskGroup<WorkerOutcome, any Error>,
        state: inout ExecutionState
    ) throws {
        let concurrencyLimit = max(1, request.limits.maximumConcurrentReads)
        while state.nextCandidate < candidates.count, state.outstandingCount < concurrencyLimit {
            try Task.checkCancellation()
            let (planIndex, candidate) = candidates[state.nextCandidate]
            group.addTask {
                try await readAndMatch(
                    candidate: candidate, at: planIndex, planKey: planKey, prefilter: prefilter,
                    accountingOnly: accountingOnly, runMatchingInWorker: runMatchingInWorker,
                    perFileMatcherLimit: perFileMatcherLimit
                )
            }
            state.nextCandidate += 1
            state.inFlight += 1
            state.maximumConcurrent = max(state.maximumConcurrent, state.inFlight)
            state.recordWindowMaximums()
        }
    }

    private func readAndMatch(
        candidate: WorkspaceSearchCandidate,
        at planIndex: Int,
        planKey: WorkspaceSearchCache.PlanKey?,
        prefilter: RawUTF8Prefilter,
        accountingOnly: AtomicFlag,
        runMatchingInWorker: Bool,
        perFileMatcherLimit: Int
    ) async throws -> WorkerOutcome {
        try Task.checkCancellation()
        let fileSizeLimit = max(0, request.limits.maximumFileSizeBytes)
        let location: WorkspaceFileSystemLocation
        do {
            location = try request.rootAuthority.location(relativePath: candidate.relativePath)
        } catch {
            return .skipped(planIndex, candidate.relativePath, .symlinkEscape, diskBytes: nil)
        }
        guard WorkspaceSearchCandidatePlanner.hasMarkdownExtension(location.relativePath) else {
            return .skipped(planIndex, candidate.relativePath, .unsupportedPhysicalFileKind, diskBytes: nil)
        }

        if let overlay = candidate.overlay {
            return try await readOverlay(
                candidate: candidate, overlay: overlay, location: location, fileSizeLimit: fileSizeLimit,
                planIndex: planIndex, accountingOnly: accountingOnly, runMatchingInWorker: runMatchingInWorker,
                perFileMatcherLimit: perFileMatcherLimit
            )
        }

        let pathKey = WorkspacePathByteKey(candidate.relativePath)
        let data: Data
        let fileAuthority: WorkspaceSearchFileAuthority?
        let utf8Scan: RawUTF8Prefilter.UTF8Scan
        let diskBytes: Int
        if let cache, let planKey, let cached = cache.lookupFile(pathKey: pathKey, planKey: planKey) {
            data = cached.data
            fileAuthority = WorkspaceSearchFileAuthority(location: location, identity: cached.identity)
            utf8Scan = cached.utf8Scan
            diskBytes = 0
        } else {
            let readLimit = fileSizeLimit < Int.max ? fileSizeLimit + 1 : fileSizeLimit
            let readResult: WorkspaceSearchFileReadResult
            do {
                readResult = try await reader.readFileWithAuthority(at: location, maximumByteCount: readLimit)
                try Task.checkCancellation()
            } catch let error as CancellationError {
                throw error
            } catch {
                return .skipped(planIndex, candidate.relativePath, Self.skipReason(for: error), diskBytes: 0)
            }
            data = readResult.data
            fileAuthority = readResult.fileAuthority
            diskBytes = data.count
            guard data.count <= fileSizeLimit else {
                return .skipped(planIndex, candidate.relativePath, .oversized(byteCount: data.count), diskBytes: diskBytes)
            }
            utf8Scan = RawUTF8Prefilter.scanUTF8(data)
            if let cache, let planKey, let identity = fileAuthority?.identity {
                cache.storeFile(.init(data: data, identity: identity, utf8Scan: utf8Scan), pathKey: pathKey, planKey: planKey)
            }
        }

        guard data.count <= fileSizeLimit else {
            return .skipped(planIndex, candidate.relativePath, .oversized(byteCount: data.count), diskBytes: diskBytes)
        }
        return evaluateDiskBytes(
            data, utf8Scan: utf8Scan, candidate: candidate, planIndex: planIndex,
            fileAuthority: fileAuthority, diskBytes: diskBytes, prefilter: prefilter,
            accountingOnly: accountingOnly, runMatchingInWorker: runMatchingInWorker,
            perFileMatcherLimit: perFileMatcherLimit
        )
    }

    private func readOverlay(
        candidate: WorkspaceSearchCandidate,
        overlay: WorkspaceSearchOverlay,
        location: WorkspaceFileSystemLocation,
        fileSizeLimit: Int,
        planIndex: Int,
        accountingOnly: AtomicFlag,
        runMatchingInWorker: Bool,
        perFileMatcherLimit: Int
    ) async throws -> WorkerOutcome {
        do {
            let authority = try await reader.validateFileAuthority(at: location)
            try Task.checkCancellation()
            let byteCount = overlay.text.utf8.count
            guard byteCount <= fileSizeLimit else {
                return .skipped(planIndex, candidate.relativePath, .oversized(byteCount: byteCount), diskBytes: nil)
            }
            if runMatchingInWorker {
                if accountingOnly.isSet { return .noMatch(planIndex, diskBytes: nil) }
                let matches = TextSearchEngine.matches(in: overlay.text, query: request.query, limit: perFileMatcherLimit)
                let fingerprint = matches.isEmpty ? nil : WorkspaceSearchContentFingerprint(text: overlay.text)
                return WorkerOutcome(
                    planIndex: planIndex,
                    payload: .matched(
                        relativePath: candidate.relativePath,
                        matches: matches,
                        fingerprint: fingerprint,
                        fileAuthority: authority
                    ),
                    diskReadByteCount: nil
                )
            }
            return WorkerOutcome(
                planIndex: planIndex,
                payload: .deferredText(text: overlay.text, relativePath: candidate.relativePath, fileAuthority: authority),
                diskReadByteCount: nil
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            return .skipped(planIndex, candidate.relativePath, Self.skipReason(for: error), diskBytes: nil)
        }
    }

    private func evaluateDiskBytes(
        _ data: Data,
        utf8Scan: RawUTF8Prefilter.UTF8Scan,
        candidate: WorkspaceSearchCandidate,
        planIndex: Int,
        fileAuthority: WorkspaceSearchFileAuthority?,
        diskBytes: Int,
        prefilter: RawUTF8Prefilter,
        accountingOnly: AtomicFlag,
        runMatchingInWorker: Bool,
        perFileMatcherLimit: Int
    ) -> WorkerOutcome {
        guard utf8Scan.isValid else {
            return .skipped(planIndex, candidate.relativePath, .invalidUTF8, diskBytes: diskBytes)
        }
        if accountingOnly.isSet {
            return .noMatch(planIndex, diskBytes: diskBytes)
        }
        if runMatchingInWorker {
            guard prefilter.mightMatch(data, hasSpecialFoldToASCII: utf8Scan.hasSpecialFoldToASCII) else {
                return .noMatch(planIndex, diskBytes: diskBytes)
            }
            let text = String(decoding: data, as: UTF8.self)
            let matches = TextSearchEngine.matches(in: text, query: request.query, limit: perFileMatcherLimit)
            let fingerprint = matches.isEmpty ? nil : WorkspaceSearchContentFingerprint(utf8Data: data)
            return WorkerOutcome(
                planIndex: planIndex,
                payload: .matched(
                    relativePath: candidate.relativePath,
                    matches: matches,
                    fingerprint: fingerprint,
                    fileAuthority: fileAuthority
                ),
                diskReadByteCount: diskBytes
            )
        }
        let text = String(decoding: data, as: UTF8.self)
        return WorkerOutcome(
            planIndex: planIndex,
            payload: .deferredText(text: text, relativePath: candidate.relativePath, fileAuthority: fileAuthority),
            diskReadByteCount: diskBytes
        )
    }

    private func processPayload(
        _ payload: WorkerPayload,
        accountingOnly: AtomicFlag,
        state: inout ExecutionState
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
                accountingOnly: accountingOnly,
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
                limit: matcherLimit(for: request.limits.maximumMatchesPerFile)
            )
            try Task.checkCancellation()
            try emitMatches(
                discovered: discovered,
                relativePath: relativePath,
                fingerprint: { WorkspaceSearchContentFingerprint(text: text) },
                fileAuthority: fileAuthority,
                accountingOnly: accountingOnly,
                state: &state
            )
        }
    }

    private func emitMatches(
        discovered: [TextSearchMatch],
        relativePath: String,
        fingerprint: () -> WorkspaceSearchContentFingerprint,
        fileAuthority: WorkspaceSearchFileAuthority?,
        accountingOnly: AtomicFlag,
        state: inout ExecutionState
    ) throws {
        let perFileLimit = max(0, request.limits.maximumMatchesPerFile)
        let fileMatches = Array(discovered.prefix(perFileLimit))
        let isPerFileTruncated = discovered.count > fileMatches.count
        let remaining = max(0, globalMatchLimit - state.totalEmittedMatchCount)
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
            accountingOnly.set()
        }
    }

    private func recordSkipped(_ skipped: WorkspaceSearchSkippedFile, state: inout ExecutionState) throws {
        state.skippedFileCount += 1
        guard state.skippedFiles.count < request.limits.maximumReportedSkippedFiles else { return }
        state.skippedFiles.append(skipped)
        try yield(.skippedFile(context, skipped))
    }

    private func emitProgressIfNeeded(
        for plan: WorkspaceSearchCandidatePlan,
        state: inout ExecutionState,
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
        try yield(.progress(context, WorkspaceSearchProgress(completedFileCount: completed, candidateFileCount: plan.candidateFileCount)))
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

    private func matcherLimit(for maximumMatchesPerFile: Int) -> Int {
        let limit = max(0, maximumMatchesPerFile)
        return limit < Int.max ? max(1, limit + 1) : Int.max
    }

    private func yield(_ event: WorkspaceSearchEvent) throws {
        try Task.checkCancellation()
        if case .terminated = continuation.yield(event) { throw WorkspaceSearchPipelineInvariantError() }
        try Task.checkCancellation()
    }

    private static func skipReason(for error: Error) -> WorkspaceSearchSkipReason {
        if let readError = error as? WorkspaceSearchFileReadError {
            return switch readError {
            case .disappeared: .disappeared
            case .unreadable: .unreadable
            case .symbolicLink: .symlinkEscape
            case .notRegularFile: .unsupportedPhysicalFileKind
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError
        {
            return .disappeared
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
            return .disappeared
        }
        return .unreadable
    }
}

private struct ExecutionState {
    var matching = true
    var nextCandidate = 0
    var inFlight = 0
    var maximumConcurrent = 0
    var maximumBuffered = 0
    var maximumOutstanding = 0
    var buffered: [Int: WorkerOutcome] = [:]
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

    var outstandingCount: Int { inFlight + buffered.count }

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

private struct WorkerOutcome: Sendable {
    let planIndex: Int
    let payload: WorkerPayload
    let diskReadByteCount: Int?

    static func skipped(
        _ planIndex: Int,
        _ relativePath: String,
        _ reason: WorkspaceSearchSkipReason,
        diskBytes: Int?
    ) -> WorkerOutcome {
        WorkerOutcome(
            planIndex: planIndex,
            payload: .skipped(WorkspaceSearchSkippedFile(relativePath: relativePath, reason: reason)),
            diskReadByteCount: diskBytes
        )
    }

    static func noMatch(_ planIndex: Int, diskBytes: Int?) -> WorkerOutcome {
        WorkerOutcome(planIndex: planIndex, payload: .noMatch, diskReadByteCount: diskBytes)
    }
}

private enum WorkerPayload: Sendable {
    case skipped(WorkspaceSearchSkippedFile)
    case noMatch
    case matched(
        relativePath: String,
        matches: [TextSearchMatch],
        fingerprint: WorkspaceSearchContentFingerprint?,
        fileAuthority: WorkspaceSearchFileAuthority?
    )
    case deferredText(
        text: String,
        relativePath: String,
        fileAuthority: WorkspaceSearchFileAuthority?
    )
}
