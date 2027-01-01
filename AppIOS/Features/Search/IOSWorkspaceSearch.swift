import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

@MainActor
final class IOSWorkspaceSearchController: ObservableObject {
    @Published private(set) var queryText = ""
    @Published private(set) var caseSensitivity: TextSearchCaseSensitivity = .smart
    @Published private(set) var wholeWord = false
    @Published private(set) var sections: [IOSWorkspaceSearchSection] = []
    @Published private(set) var statusText = "Search Markdown files in this folder."
    @Published private(set) var isSearching = false

    var hasQuery: Bool {
        !queryText.isEmpty
    }

    var cachedReadCountForTesting: Int {
        readCache.count
    }

    let maximumMatchesPerFile: Int
    let maximumMatchesPerQuery: Int
    var task: Task<Void, Never>?
    var generation: UInt64 = 0
    /// Disk reads reused for buffer edits and root refreshes with an unchanged tree.
    /// A tree change or an explicit search reads every file again.
    /// A provider change drops that one path so the next search cannot reuse stale text.
    var readCache = IOSWorkspaceSearchReadCache()

    static let concurrentBatchSize = 6
    static let publishInterval: Duration = .milliseconds(50)

    init(
        maximumMatchesPerFile: Int = IOSWorkspaceSearchLimits.maximumMatchesPerFile,
        maximumMatchesPerQuery: Int = IOSWorkspaceSearchLimits.maximumMatchesPerQuery
    ) {
        self.maximumMatchesPerFile = maximumMatchesPerFile
        self.maximumMatchesPerQuery = maximumMatchesPerQuery
    }

    func scheduleSearch(
        query: String? = nil,
        caseSensitivity: TextSearchCaseSensitivity? = nil,
        wholeWord: Bool? = nil,
        environment: IOSWorkspaceSearchEnvironment,
        immediate: Bool = false,
        reusingReads: Bool = false
    ) {
        if !reusingReads { readCache.removeAll() }
        if let query, query != queryText { queryText = query }
        if let caseSensitivity, caseSensitivity != self.caseSensitivity { self.caseSensitivity = caseSensitivity }
        if let wholeWord, wholeWord != self.wholeWord { self.wholeWord = wholeWord }
        task?.cancel()
        task = nil
        generation &+= 1
        let token = generation
        let textQuery = TextSearchQuery(
            pattern: queryText, caseSensitivity: self.caseSensitivity, wholeWord: self.wholeWord
        )
        if let rejection = IOSWorkspaceSearchHelpers.rejection(for: textQuery, scope: environment.scope) {
            sections = []
            isSearching = false
            statusText = rejection
            return
        }
        isSearching = true
        if sections.isEmpty { statusText = "Searching…" }
        task = Task { [weak self] in
            if !immediate { try? await Task.sleep(nanoseconds: 200_000_000) }
            guard !Task.isCancelled, let self, generation == token else { return }
            await run(token: token, query: textQuery, environment: environment)
        }
    }

    func searchNow(
        query: String, environment: IOSWorkspaceSearchEnvironment,
        caseSensitivity: TextSearchCaseSensitivity? = nil, wholeWord: Bool = false
    ) async {
        scheduleSearch(
            query: query, caseSensitivity: caseSensitivity, wholeWord: wholeWord,
            environment: environment, immediate: true
        )
        await task?.value
    }

    func report(_ message: String) {
        statusText = message
    }

    func cancel() {
        task?.cancel()
        task = nil
        generation &+= 1
        readCache.removeAll()
        if isSearching { isSearching = false }
    }

    /// Drops one cached read. The open search, if any, is rescheduled by the caller.
    func invalidateCachedRead(_ location: IOSFileLocation) {
        readCache.remove(location)
    }

    enum Load: Sendable {
        case text(String), tooLarge, unsupportedEncoding, unavailable, failed, folderChanged, cancelled
    }

    struct Pass {
        var produced: [IOSWorkspaceSearchSection] = []
        var progress: IOSWorkspaceSearchProgress
        var seenPaths: [String: Int] = [:]
        var probesAfterCap = 0
    }

    struct SearchRun {
        let token: UInt64
        let query: TextSearchQuery
        let environment: IOSWorkspaceSearchEnvironment
        let session: IOSWorkspaceSearchSession?
    }

    struct PreloadedItem {
        let index: Int
        let entry: IOSWorkspaceEntry
        let cached: Load?
        let isOpen: Bool
    }

    struct BatchItem: Sendable {
        let index: Int
        let loaded: Load
        let cacheable: Bool
        let hits: [IOSWorkspaceSearchHit]
        let truncated: Bool
    }

    func publish(token: UInt64, pass: Pass, searching: Bool) {
        guard generation == token, !Task.isCancelled else { return }
        var progress = pass.progress
        progress.fileCount = pass.produced.count
        progress.searching = searching
        sections = pass.produced
        isSearching = searching
        statusText = IOSWorkspaceSearchStatus.describe(progress)
    }
}

private extension IOSWorkspaceSearchController {
    func run(token: UInt64, query: TextSearchQuery, environment: IOSWorkspaceSearchEnvironment) async {
        let classified = IOSWorkspaceSearchHelpers.documents(in: environment.entries)
        let stoppedAfterLimit = classified.ready.count > IOSWorkspaceSearchLimits.maximumFiles
        let ready = stoppedAfterLimit
            ? Array(classified.ready.prefix(IOSWorkspaceSearchLimits.maximumFiles)) : classified.ready
        var pass = Pass(progress: IOSWorkspaceSearchProgress(
            matchLimit: maximumMatchesPerQuery, skippedUnavailable: classified.unavailable,
            stoppedAfterFileLimit: stoppedAfterLimit
        ))
        if let open = environment.openDocument { readCache.remove(open) }
        var session: IOSWorkspaceSearchSession?
        if let beginSession = environment.beginSession {
            do {
                session = try beginSession()
            } catch {
                if let failure = error as? IOSWorkspaceFailure, failure == .grantChanged || failure == .outsideGrant {
                    pass.progress.folderChanged = true
                }
                publish(token: token, pass: pass, searching: false)
                return
            }
        }
        defer { session?.finish() }
        let context = SearchRun(token: token, query: query, environment: environment, session: session)
        await executeSearch(ready: ready, context: context, pass: &pass)
        publish(token: token, pass: pass, searching: false)
    }

    func executeSearch(ready: [IOSWorkspaceEntry], context: SearchRun, pass: inout Pass) async {
        var nextPublish = ContinuousClock.now.advanced(by: Self.publishInterval)
        var index = 0
        while index < ready.count {
            if Task.isCancelled || generation != context.token { return }
            let keepGoing: Bool
            if let session = context.session,
               maximumMatchesPerQuery - pass.progress.matchCount > Self.concurrentBatchSize
            {
                let end = min(ready.count, index + Self.concurrentBatchSize)
                keepGoing = await visitBatch(
                    Array(ready[index ..< end]), session: session, context: context, pass: &pass
                )
                index = end
            } else {
                keepGoing = await visitOne(ready[index], context: context, pass: &pass)
                index += 1
            }
            if !keepGoing { break }
            let now = ContinuousClock.now
            if now >= nextPublish {
                publish(token: context.token, pass: pass, searching: true)
                nextPublish = now.advanced(by: Self.publishInterval)
            }
        }
    }

    func visitBatch(
        _ entries: [IOSWorkspaceEntry], session: IOSWorkspaceSearchSession, context: SearchRun, pass: inout Pass
    ) async -> Bool {
        let epoch = readCache.epoch
        let preloaded = entries.enumerated().map { offset, entry -> PreloadedItem in
            if let open = context.environment.openDocument,
               IOSWorkspaceSearchHelpers.sameFile(open, entry.location)
            {
                return PreloadedItem(index: offset, entry: entry, cached: .text(open.text), isOpen: true)
            }
            return PreloadedItem(index: offset, entry: entry, cached: readCache.load(entry.location), isOpen: false)
        }
        let results = await Self.matchBatch(
            preloaded: preloaded, read: session.read, query: context.query, perFile: maximumMatchesPerFile
        )
        guard !Task.isCancelled, generation == context.token else { return false }
        for item in results {
            let entry = entries[item.index]
            if item.cacheable { cacheIfValid(item.loaded, for: entry.location, token: context.token, epoch: epoch) }
            if !applyLoaded(item.loaded, entry: entry, hits: item.hits, truncated: item.truncated, pass: &pass) {
                return false
            }
        }
        return !pass.progress.folderChanged && !pass.progress.queryTruncated
    }

    func visitOne(_ entry: IOSWorkspaceEntry, context: SearchRun, pass: inout Pass) async -> Bool {
        let capped = pass.progress.matchCount >= maximumMatchesPerQuery
        if capped, pass.probesAfterCap >= IOSWorkspaceSearchLimits.truncationProbeFiles {
            pass.progress.stoppedBeforeRemainingFiles = true
            return false
        }
        let loaded = await load(entry, context: context)
        guard case let .text(text) = loaded else {
            return applyLoaded(loaded, entry: entry, hits: [], truncated: false, pass: &pass)
        }
        let remaining = capped ? 1 : (maximumMatchesPerQuery - pass.progress.matchCount)
        let perFile = capped ? 1 : maximumMatchesPerFile
        let found = await Task.detached(priority: .userInitiated) {
            IOSWorkspaceTextSearch.hits(in: text, query: context.query, fileLimit: perFile, remaining: remaining)
        }.value
        guard !Task.isCancelled, generation == context.token else { return false }
        return applyLoaded(loaded, entry: entry, hits: found.hits, truncated: found.truncated, pass: &pass)
    }

    func applyLoaded(
        _ loaded: Load, entry: IOSWorkspaceEntry, hits: [IOSWorkspaceSearchHit], truncated: Bool, pass: inout Pass
    ) -> Bool {
        if pass.progress.matchCount >= maximumMatchesPerQuery {
            return applyCapped(loaded, hasHits: !hits.isEmpty, pass: &pass)
        }
        switch loaded {
        case .cancelled: return false
        case .folderChanged:
            pass.progress.folderChanged = true
            return false
        case .tooLarge: pass.progress.skippedLarge += 1
        case .unsupportedEncoding: pass.progress.skippedEncoding += 1
        case .unavailable: pass.progress.skippedUnavailable += 1
        case .failed: pass.progress.skippedOther += 1
        case .text: return recordMatches(entry: entry, hits: hits, truncated: truncated, pass: &pass)
        }
        return true
    }

    func applyCapped(_ loaded: Load, hasHits: Bool, pass: inout Pass) -> Bool {
        if pass.probesAfterCap >= IOSWorkspaceSearchLimits.truncationProbeFiles {
            pass.progress.stoppedBeforeRemainingFiles = true
            return false
        }
        pass.probesAfterCap += 1
        switch loaded {
        case .cancelled: return false
        case .folderChanged:
            pass.progress.folderChanged = true
            return false
        case .text where hasHits:
            pass.progress.queryTruncated = true
            return false
        default: return true
        }
    }

    func recordMatches(
        entry: IOSWorkspaceEntry, hits: [IOSWorkspaceSearchHit], truncated: Bool, pass: inout Pass
    ) -> Bool {
        let remaining = maximumMatchesPerQuery - pass.progress.matchCount
        let took = Array(hits.prefix(remaining))
        if hits.count > remaining || (truncated && remaining <= maximumMatchesPerFile) {
            pass.progress.queryTruncated = true
        }
        pass.progress.matchCount += took.count
        if !took.isEmpty {
            pass.produced.append(IOSWorkspaceSearchHelpers.section(
                entry, hits: took, truncated: truncated && pass.progress.matchCount < maximumMatchesPerQuery,
                seenPaths: &pass.seenPaths
            ))
        }
        return !pass.progress.queryTruncated
    }

    func load(_ entry: IOSWorkspaceEntry, context: SearchRun) async -> Load {
        if let open = context.environment.openDocument,
           IOSWorkspaceSearchHelpers.sameFile(open, entry.location) { return .text(open.text) }
        if let cached = readCache.load(entry.location) { return cached }
        let epoch = readCache.epoch
        let loaded: Load
        do {
            let text: String = if let session = context.session {
                try await session.read(entry.location)
            } else {
                try await context.environment.read(entry.location)
            }
            if Task.isCancelled || generation != context.token { return .cancelled }
            loaded = .text(text)
        } catch { loaded = IOSWorkspaceSearchHelpers.classify(error) }
        cacheIfValid(loaded, for: entry.location, token: context.token, epoch: epoch)
        return loaded
    }

    func cacheIfValid(_ loaded: Load, for location: IOSFileLocation, token: UInt64, epoch: UInt64) {
        guard !Task.isCancelled, generation == token, readCache.epoch == epoch else { return }
        switch loaded {
        case .text, .tooLarge, .unsupportedEncoding: readCache.store(loaded, for: location)
        default: break
        }
    }

    nonisolated static func matchBatch(
        preloaded: [PreloadedItem], read: @escaping @Sendable (IOSFileLocation) async throws -> String,
        query: TextSearchQuery, perFile: Int
    ) async -> [BatchItem] {
        await withTaskGroup(of: BatchItem.self) { group in
            for item in preloaded {
                let location = item.entry.location
                group.addTask(priority: .userInitiated) {
                    let loaded: Load
                    if let cached = item.cached {
                        loaded = cached
                    } else {
                        do {
                            let text = try await read(location)
                            loaded = Task.isCancelled ? .cancelled : .text(text)
                        } catch { loaded = IOSWorkspaceSearchHelpers.classify(error) }
                    }
                    let cacheable = item.cached == nil && !item.isOpen
                    guard case let .text(text) = loaded, !Task.isCancelled else {
                        return BatchItem(
                            index: item.index, loaded: loaded, cacheable: cacheable, hits: [], truncated: false
                        )
                    }
                    let found = IOSWorkspaceTextSearch.hits(
                        in: text, query: query, fileLimit: perFile, remaining: perFile
                    )
                    return BatchItem(
                        index: item.index, loaded: loaded, cacheable: cacheable,
                        hits: found.hits, truncated: found.truncated
                    )
                }
            }
            var items: [BatchItem] = []
            items.reserveCapacity(preloaded.count)
            for await item in group {
                items.append(item)
            }
            return items.sorted { $0.index < $1.index }
        }
    }
}
