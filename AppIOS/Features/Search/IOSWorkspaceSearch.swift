import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

enum IOSWorkspaceSearchReadError: Error, Equatable {
    case tooLarge
    case unsupportedEncoding
}

enum IOSWorkspaceSearchLimits {
    static let maximumFileBytes = 512 * 1024
    static let maximumMatchesPerFile = 200
    static let maximumMatchesPerQuery = 2000
    static let maximumFiles = 5000
    /// After the match cap, read at most this many later files to see whether another
    /// match exists. The rest stay unread, and the status says so instead of claiming
    /// the cap was proven.
    static let truncationProbeFiles = 8
}

struct IOSWorkspaceSearchOpenDocument: Equatable {
    let workspaceID: IOSWorkspaceIdentity
    let relativePath: String
    let text: String
}

/// Holds one workspace lease for the lifetime of a search pass and performs
/// file reads + UTF-8 decoding off the main actor.
struct IOSWorkspaceSearchSession: Sendable {
    let read: @Sendable (IOSFileLocation) async throws -> String
    let finish: @MainActor () -> Void
}

struct IOSWorkspaceSearchEnvironment {
    var scope: IOSWorkspaceScope?
    var entries: [IOSWorkspaceEntry]
    var openDocument: IOSWorkspaceSearchOpenDocument?
    var read: @MainActor (IOSFileLocation) async throws -> String
    var beginSession: (@MainActor () throws -> IOSWorkspaceSearchSession)?
}

struct IOSWorkspaceSearchHit: Identifiable, Equatable {
    let id: String
    let range: NSRange
    let line: Int
    let preview: String
    let previewMatchRange: NSRange
    let matchedText: String
}

struct IOSWorkspaceSearchSection: Identifiable {
    let id: String
    let relativePath: String
    let location: IOSFileLocation
    let hits: [IOSWorkspaceSearchHit]
    let truncated: Bool
}

struct IOSWorkspaceSearchProgress: Equatable {
    var matchCount = 0
    var fileCount = 0
    var searching = false
    var queryTruncated = false
    var matchLimit = IOSWorkspaceSearchLimits.maximumMatchesPerQuery
    var skippedLarge = 0
    var skippedEncoding = 0
    var skippedUnavailable = 0
    var skippedOther = 0
    var stoppedAfterFileLimit = false
    /// The match cap was reached and later files were left unread. This is not proof
    /// that another match exists.
    var stoppedBeforeRemainingFiles = false
    var folderChanged = false
}

enum IOSWorkspaceSearchStatus {
    static func describe(_ progress: IOSWorkspaceSearchProgress) -> String {
        if progress.folderChanged {
            return "The folder changed. Search again."
        }
        let matchCount = progress.matchCount
        let fileCount = progress.fileCount
        let searching = progress.searching
        let base: String
        if searching, matchCount == 0 {
            base = "Searching…"
        } else if matchCount == 0 {
            base = "No matches"
        } else {
            let matches = matchCount == 1 ? "match" : "matches"
            let files = fileCount == 1 ? "file" : "files"
            if searching {
                base = "Searching… \(matchCount) \(matches) in \(fileCount) \(files) so far"
            } else {
                base = "\(matchCount) \(matches) in \(fileCount) \(files)"
            }
        }
        var notes: [String] = []
        if progress.queryTruncated {
            notes.append("Showing the first \(progress.matchLimit) matches")
        }
        if progress.stoppedBeforeRemainingFiles {
            notes.append("Later files were not searched")
        }
        if progress.stoppedAfterFileLimit {
            notes.append("Stopped after \(IOSWorkspaceSearchLimits.maximumFiles) files")
        }
        let skipped: [(count: Int, one: String, many: String)] = [
            (progress.skippedLarge, "1 file is too large", "files are too large"),
            (progress.skippedEncoding, "1 file is not plain UTF-8", "files are not plain UTF-8"),
            (progress.skippedUnavailable, "1 file is unavailable", "files are unavailable"),
            (progress.skippedOther, "1 file could not be read", "files could not be read"),
        ]
        for item in skipped where item.count > 0 {
            notes.append(item.count == 1 ? item.one : "\(item.count) \(item.many)")
        }
        guard !notes.isEmpty else { return base }
        return base + ". " + notes.joined(separator: ". ")
    }
}

enum IOSWorkspaceTextSearch {
    static func containsMatch(in text: String, query: TextSearchQuery) -> Bool {
        !TextSearchEngine.matches(in: text, query: query, limit: 1).isEmpty
    }

    static func hits(
        in text: String,
        query: TextSearchQuery,
        fileLimit: Int,
        remaining: Int
    ) -> (hits: [IOSWorkspaceSearchHit], truncated: Bool) {
        let limit = min(max(fileLimit, 0), max(remaining, 0))
        guard limit > 0 else { return ([], remaining <= 0) }
        let found = TextSearchEngine.matches(in: text, query: query, limit: limit + 1)
        let truncated = found.count > limit
        let source = text as NSString
        let hits = found.prefix(limit).enumerated().compactMap { index, match -> IOSWorkspaceSearchHit? in
            guard NSMaxRange(match.range) <= source.length else { return nil }
            return IOSWorkspaceSearchHit(
                id: "\(index):\(match.range.location):\(match.range.length)",
                range: match.range,
                line: match.line,
                preview: match.preview,
                previewMatchRange: match.previewMatchRange,
                matchedText: source.substring(with: match.range)
            )
        }
        return (hits, truncated)
    }
}

private enum IOSWorkspaceSearchIndex {
    static func documents(
        in entries: [IOSWorkspaceEntry]
    ) -> (ready: [IOSWorkspaceEntry], unavailable: Int) {
        var ready: [IOSWorkspaceEntry] = []
        var unavailable = 0
        func walk(_ entries: [IOSWorkspaceEntry]) {
            for entry in entries {
                switch entry.kind {
                case .document:
                    switch entry.availability {
                    case .available:
                        ready.append(entry)
                    case .downloading, .offline, .unavailable:
                        unavailable += 1
                    case .removed:
                        break
                    }
                case .directory, .image, .other:
                    walk(entry.children)
                }
            }
        }
        walk(entries)
        ready.sort { $0.location.relativePath < $1.location.relativePath }
        return (ready, unavailable)
    }

    static func sameFile(_ lhs: IOSWorkspaceSearchOpenDocument, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }
}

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

    private let maximumMatchesPerFile: Int
    private let maximumMatchesPerQuery: Int
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    /// Disk reads reused for buffer edits and root refreshes with an unchanged tree.
    /// A tree change or an explicit search reads every file again.
    /// A provider change drops that one path so the next search cannot reuse stale text.
    private var readCache = IOSWorkspaceSearchReadCache()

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
        if let caseSensitivity, caseSensitivity != self.caseSensitivity {
            self.caseSensitivity = caseSensitivity
        }
        if let wholeWord, wholeWord != self.wholeWord { self.wholeWord = wholeWord }
        task?.cancel()
        task = nil
        generation &+= 1
        let token = generation
        let textQuery = TextSearchQuery(
            pattern: queryText,
            caseSensitivity: self.caseSensitivity,
            wholeWord: self.wholeWord
        )
        if textQuery.pattern.isEmpty {
            sections = []
            isSearching = false
            statusText = environment.scope == .directory
                ? "Search Markdown files in this folder."
                : "Open a folder to search across files."
            return
        }
        if let rejection = rejection(for: textQuery) {
            sections = []
            isSearching = false
            statusText = rejection
            return
        }
        guard environment.scope == .directory else {
            sections = []
            isSearching = false
            statusText = "Open a folder to search across files."
            return
        }
        isSearching = true
        if sections.isEmpty { statusText = "Searching…" }
        task = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled, let self, generation == token else { return }
            await run(token: token, query: textQuery, environment: environment)
        }
    }

    func searchNow(
        query: String,
        environment: IOSWorkspaceSearchEnvironment,
        caseSensitivity: TextSearchCaseSensitivity? = nil,
        wholeWord: Bool = false
    ) async {
        scheduleSearch(
            query: query,
            caseSensitivity: caseSensitivity,
            wholeWord: wholeWord,
            environment: environment,
            immediate: true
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

    var cachedReadCountForTesting: Int {
        readCache.count
    }

    private func rejection(for query: TextSearchQuery) -> String? {
        if query.pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            return "The search text is too long."
        }
        if query.pattern.contains(where: \.isNewline) {
            return "The search text cannot contain a line break."
        }
        return nil
    }

    private struct SearchPass {
        var produced: [IOSWorkspaceSearchSection] = []
        var matchCount = 0
        var skippedLarge = 0
        var skippedEncoding = 0
        var skippedUnavailable = 0
        var skippedOther = 0
        var queryTruncated = false
        var stoppedBeforeRemainingFiles = false
        var folderChanged = false
        var seenPaths: [String: Int] = [:]
        var probesAfterCap = 0
    }

    private static let concurrentBatchSize = 6
    private static let publishInterval: Duration = .milliseconds(50)

    private func run(
        token: UInt64,
        query: TextSearchQuery,
        environment: IOSWorkspaceSearchEnvironment
    ) async {
        let classified = IOSWorkspaceSearchIndex.documents(in: environment.entries)
        var ready = classified.ready
        let stoppedAfterFileLimit = ready.count > IOSWorkspaceSearchLimits.maximumFiles
        if stoppedAfterFileLimit {
            ready = Array(ready.prefix(IOSWorkspaceSearchLimits.maximumFiles))
        }
        var pass = SearchPass(skippedUnavailable: classified.unavailable)
        if let open = environment.openDocument {
            readCache.remove(open)
        }
        var session: IOSWorkspaceSearchSession?
        if let beginSession = environment.beginSession {
            do {
                session = try beginSession()
            } catch {
                if let failure = error as? IOSWorkspaceFailure,
                   failure == .grantChanged || failure == .outsideGrant
                {
                    pass.folderChanged = true
                }
                publish(
                    token: token,
                    sections: pass.produced,
                    progress: progress(pass, searching: false, stoppedAfterFileLimit: stoppedAfterFileLimit)
                )
                return
            }
        }
        defer { session?.finish() }

        var nextPublish = ContinuousClock.now.advanced(by: Self.publishInterval)
        var index = 0
        while index < ready.count {
            if Task.isCancelled || generation != token { return }
            let remainingMatches = maximumMatchesPerQuery - pass.matchCount
            if let session, remainingMatches > Self.concurrentBatchSize {
                let batchEnd = min(ready.count, index + Self.concurrentBatchSize)
                let slice = Array(ready[index ..< batchEnd])
                let keepGoing = await visitConcurrentBatch(
                    slice,
                    session: session,
                    token: token,
                    query: query,
                    environment: environment,
                    pass: &pass
                )
                index = batchEnd
                if !keepGoing { break }
            } else {
                let keepGoing = await visit(
                    ready[index],
                    session: session,
                    token: token,
                    query: query,
                    environment: environment,
                    pass: &pass
                )
                index += 1
                if !keepGoing { break }
            }
            let now = ContinuousClock.now
            if now >= nextPublish {
                publish(
                    token: token,
                    sections: pass.produced,
                    progress: progress(pass, searching: true, stoppedAfterFileLimit: stoppedAfterFileLimit)
                )
                nextPublish = now.advanced(by: Self.publishInterval)
            }
        }
        publish(
            token: token,
            sections: pass.produced,
            progress: progress(pass, searching: false, stoppedAfterFileLimit: stoppedAfterFileLimit)
        )
    }

    private static func section(
        _ entry: IOSWorkspaceEntry,
        hits found: [IOSWorkspaceSearchHit],
        truncated: Bool,
        seenPaths: inout [String: Int]
    ) -> IOSWorkspaceSearchSection {
        let path = entry.location.relativePath.isEmpty ? "Untitled" : entry.location.relativePath
        let ordinal = seenPaths[path, default: 0]
        seenPaths[path] = ordinal + 1
        let identity = ordinal == 0 ? path : "\(path)#\(ordinal)"
        let hits = found.enumerated().map { index, hit in
            IOSWorkspaceSearchHit(
                id: "\(identity)#\(index)#\(hit.range.location)",
                range: hit.range,
                line: hit.line,
                preview: hit.preview,
                previewMatchRange: hit.previewMatchRange,
                matchedText: hit.matchedText
            )
        }
        return IOSWorkspaceSearchSection(
            id: identity,
            relativePath: path,
            location: entry.location,
            hits: hits,
            truncated: truncated
        )
    }

    private func publish(
        token: UInt64,
        sections: [IOSWorkspaceSearchSection],
        progress: IOSWorkspaceSearchProgress
    ) {
        guard generation == token, !Task.isCancelled else { return }
        var progress = progress
        progress.fileCount = sections.count
        self.sections = sections
        isSearching = progress.searching
        statusText = IOSWorkspaceSearchStatus.describe(progress)
    }

    enum Load: Sendable {
        case text(String)
        case tooLarge
        case unsupportedEncoding
        case unavailable
        case failed
        case folderChanged
        case cancelled
    }

    private nonisolated static func classifyReadError(_ error: Error) -> Load {
        if error is CancellationError { return .cancelled }
        if let readError = error as? IOSWorkspaceSearchReadError {
            switch readError {
            case .tooLarge: return .tooLarge
            case .unsupportedEncoding: return .unsupportedEncoding
            }
        }
        if let failure = error as? IOSWorkspaceFailure {
            switch failure {
            case .tooLarge: return .tooLarge
            case .downloading, .offline, .unavailable, .notFound: return .unavailable
            case .grantChanged, .outsideGrant: return .folderChanged
            default: return .failed
            }
        }
        return .failed
    }

    private func cacheIfValid(_ loaded: Load, for location: IOSFileLocation, token: UInt64, epoch: UInt64) {
        guard !Task.isCancelled, generation == token, readCache.epoch == epoch else { return }
        switch loaded {
        case .text, .tooLarge, .unsupportedEncoding:
            readCache.store(loaded, for: location)
        default:
            break
        }
    }

    private func load(
        _ entry: IOSWorkspaceEntry,
        session: IOSWorkspaceSearchSession?,
        environment: IOSWorkspaceSearchEnvironment,
        token: UInt64
    ) async -> Load {
        if let open = environment.openDocument, IOSWorkspaceSearchIndex.sameFile(open, entry.location) {
            return .text(open.text)
        }
        if let cached = readCache.load(entry.location) {
            return cached
        }
        let epoch = readCache.epoch
        let loaded: Load
        do {
            let text: String = if let session {
                try await session.read(entry.location)
            } else {
                try await environment.read(entry.location)
            }
            if Task.isCancelled || generation != token { return .cancelled }
            loaded = .text(text)
        } catch {
            loaded = Self.classifyReadError(error)
        }
        cacheIfValid(loaded, for: entry.location, token: token, epoch: epoch)
        return loaded
    }
}

extension IOSWorkspaceSearchController {
    private struct BatchItemResult: Sendable {
        let index: Int
        let loaded: Load
        let cacheable: Bool
        let hits: [IOSWorkspaceSearchHit]
        let truncated: Bool
    }

    private func visitConcurrentBatch(
        _ entries: [IOSWorkspaceEntry],
        session: IOSWorkspaceSearchSession,
        token: UInt64,
        query: TextSearchQuery,
        environment: IOSWorkspaceSearchEnvironment,
        pass: inout SearchPass
    ) async -> Bool {
        let epoch = readCache.epoch
        let perFile = maximumMatchesPerFile
        var preloaded: [(index: Int, entry: IOSWorkspaceEntry, cached: Load?, isOpen: Bool)] = []
        preloaded.reserveCapacity(entries.count)
        for (offset, entry) in entries.enumerated() {
            if let open = environment.openDocument, IOSWorkspaceSearchIndex.sameFile(open, entry.location) {
                preloaded.append((offset, entry, .text(open.text), true))
            } else if let cached = readCache.load(entry.location) {
                preloaded.append((offset, entry, cached, false))
            } else {
                preloaded.append((offset, entry, nil, false))
            }
        }
        let results: [BatchItemResult] = await withTaskGroup(of: BatchItemResult.self) { group in
            for item in preloaded {
                let location = item.entry.location
                let cached = item.cached
                let isOpen = item.isOpen
                let read = session.read
                group.addTask(priority: .userInitiated) {
                    let loaded: Load
                    if let cached {
                        loaded = cached
                    } else {
                        do {
                            let text = try await read(location)
                            loaded = Task.isCancelled ? .cancelled : .text(text)
                        } catch {
                            loaded = Self.classifyReadError(error)
                        }
                    }
                    if case let .text(text) = loaded, !Task.isCancelled {
                        let found = IOSWorkspaceTextSearch.hits(
                            in: text,
                            query: query,
                            fileLimit: perFile,
                            remaining: perFile
                        )
                        return BatchItemResult(
                            index: item.index,
                            loaded: loaded,
                            cacheable: cached == nil && !isOpen,
                            hits: found.hits,
                            truncated: found.truncated
                        )
                    }
                    return BatchItemResult(
                        index: item.index,
                        loaded: loaded,
                        cacheable: cached == nil && !isOpen,
                        hits: [],
                        truncated: false
                    )
                }
            }
            var collected: [BatchItemResult] = []
            collected.reserveCapacity(preloaded.count)
            for await item in group {
                collected.append(item)
            }
            return collected.sorted { $0.index < $1.index }
        }
        guard !Task.isCancelled, generation == token else { return false }
        for item in results {
            let entry = entries[item.index]
            if item.cacheable {
                cacheIfValid(item.loaded, for: entry.location, token: token, epoch: epoch)
            }
            if pass.matchCount >= maximumMatchesPerQuery {
                if pass.probesAfterCap >= IOSWorkspaceSearchLimits.truncationProbeFiles {
                    pass.stoppedBeforeRemainingFiles = true
                    return false
                }
                pass.probesAfterCap += 1
                switch item.loaded {
                case .cancelled:
                    return false
                case .folderChanged:
                    pass.folderChanged = true
                    return false
                case .text:
                    if !item.hits.isEmpty {
                        pass.queryTruncated = true
                        return false
                    }
                default:
                    break
                }
                continue
            }
            switch item.loaded {
            case .cancelled:
                return false
            case .folderChanged:
                pass.folderChanged = true
                return false
            case .tooLarge:
                pass.skippedLarge += 1
            case .unsupportedEncoding:
                pass.skippedEncoding += 1
            case .unavailable:
                pass.skippedUnavailable += 1
            case .failed:
                pass.skippedOther += 1
            case .text:
                let remaining = maximumMatchesPerQuery - pass.matchCount
                let took = Array(item.hits.prefix(remaining))
                let exceededQuery = item.hits.count > remaining || (item.truncated && remaining <= perFile)
                pass.matchCount += took.count
                if exceededQuery {
                    pass.queryTruncated = true
                }
                if !took.isEmpty {
                    pass.produced.append(Self.section(
                        entry,
                        hits: took,
                        truncated: item.truncated && pass.matchCount < maximumMatchesPerQuery,
                        seenPaths: &pass.seenPaths
                    ))
                }
                if pass.queryTruncated { return false }
            }
        }
        return !pass.folderChanged && !pass.queryTruncated
    }

    /// Returns false when the search should stop. A capped file is only probed.
    private func visit(
        _ entry: IOSWorkspaceEntry,
        session: IOSWorkspaceSearchSession?,
        token: UInt64,
        query: TextSearchQuery,
        environment: IOSWorkspaceSearchEnvironment,
        pass: inout SearchPass
    ) async -> Bool {
        let capped = pass.matchCount >= maximumMatchesPerQuery
        if capped, pass.probesAfterCap >= IOSWorkspaceSearchLimits.truncationProbeFiles {
            pass.stoppedBeforeRemainingFiles = true
            return false
        }
        if capped { pass.probesAfterCap += 1 }
        let loaded = await load(entry, session: session, environment: environment, token: token)
        if capped {
            return await probe(loaded, query: query, token: token, pass: &pass)
        }
        guard await record(loaded, entry: entry, query: query, token: token, pass: &pass) else { return false }
        return !pass.folderChanged && !pass.queryTruncated
    }

    private func probe(
        _ loaded: Load,
        query: TextSearchQuery,
        token: UInt64,
        pass: inout SearchPass
    ) async -> Bool {
        guard case let .text(text) = loaded else {
            switch loaded {
            case .cancelled:
                return false
            case .folderChanged:
                pass.folderChanged = true
                return false
            default:
                return true
            }
        }
        let found = await Task.detached(priority: .userInitiated) {
            IOSWorkspaceTextSearch.containsMatch(in: text, query: query)
        }.value
        if Task.isCancelled || generation != token { return false }
        if found {
            pass.queryTruncated = true
            return false
        }
        return true
    }

    private func record(
        _ loaded: Load,
        entry: IOSWorkspaceEntry,
        query: TextSearchQuery,
        token: UInt64,
        pass: inout SearchPass
    ) async -> Bool {
        switch loaded {
        case .cancelled:
            return false
        case .folderChanged:
            pass.folderChanged = true
        case .tooLarge:
            pass.skippedLarge += 1
        case .unsupportedEncoding:
            pass.skippedEncoding += 1
        case .unavailable:
            pass.skippedUnavailable += 1
        case .failed:
            pass.skippedOther += 1
        case let .text(text):
            let remaining = maximumMatchesPerQuery - pass.matchCount
            let perFile = maximumMatchesPerFile
            // Matching stays off the main actor; only the read and this update do not.
            let found = await Task.detached(priority: .userInitiated) {
                IOSWorkspaceTextSearch.hits(
                    in: text,
                    query: query,
                    fileLimit: perFile,
                    remaining: remaining
                )
            }.value
            if Task.isCancelled || generation != token { return false }
            pass.matchCount += found.hits.count
            if found.truncated, remaining <= maximumMatchesPerFile {
                pass.queryTruncated = true
            }
            if !found.hits.isEmpty {
                pass.produced.append(Self.section(
                    entry,
                    hits: found.hits,
                    truncated: found.truncated && pass.matchCount < maximumMatchesPerQuery,
                    seenPaths: &pass.seenPaths
                ))
            }
        }
        return true
    }

    private func progress(
        _ pass: SearchPass,
        searching: Bool,
        stoppedAfterFileLimit: Bool
    ) -> IOSWorkspaceSearchProgress {
        IOSWorkspaceSearchProgress(
            matchCount: pass.matchCount,
            searching: searching,
            queryTruncated: pass.queryTruncated,
            matchLimit: maximumMatchesPerQuery,
            skippedLarge: pass.skippedLarge,
            skippedEncoding: pass.skippedEncoding,
            skippedUnavailable: pass.skippedUnavailable,
            skippedOther: pass.skippedOther,
            stoppedAfterFileLimit: stoppedAfterFileLimit,
            stoppedBeforeRemainingFiles: pass.stoppedBeforeRemainingFiles,
            folderChanged: pass.folderChanged
        )
    }
}
