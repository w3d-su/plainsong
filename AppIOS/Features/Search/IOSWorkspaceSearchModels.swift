import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

enum IOSWorkspaceSearchReadError: Error, Equatable { case tooLarge, unsupportedEncoding }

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
    private struct SkipMessage {
        let count: Int
        let singular: String
        let plural: String
    }

    static func describe(_ progress: IOSWorkspaceSearchProgress) -> String {
        if progress.folderChanged { return "The folder changed. Search again." }
        let base: String
        if progress.searching, progress.matchCount == 0 {
            base = "Searching…"
        } else if progress.matchCount == 0 {
            base = "No matches"
        } else {
            let matches = progress.matchCount == 1 ? "match" : "matches"
            let files = progress.fileCount == 1 ? "file" : "files"
            base = progress.searching
                ? "Searching… \(progress.matchCount) \(matches) in \(progress.fileCount) \(files) so far"
                : "\(progress.matchCount) \(matches) in \(progress.fileCount) \(files)"
        }
        var notes: [String] = []
        if progress.queryTruncated { notes.append("Showing the first \(progress.matchLimit) matches") }
        if progress.stoppedBeforeRemainingFiles { notes.append("Later files were not searched") }
        if progress.stoppedAfterFileLimit {
            notes.append("Stopped after \(IOSWorkspaceSearchLimits.maximumFiles) files")
        }
        let skipped = [
            SkipMessage(count: progress.skippedLarge, singular: "1 file is too large", plural: "files are too large"),
            SkipMessage(
                count: progress.skippedEncoding,
                singular: "1 file is not plain UTF-8",
                plural: "files are not plain UTF-8"
            ),
            SkipMessage(
                count: progress.skippedUnavailable,
                singular: "1 file is unavailable",
                plural: "files are unavailable"
            ),
            SkipMessage(
                count: progress.skippedOther,
                singular: "1 file could not be read",
                plural: "files could not be read"
            ),
        ]
        for item in skipped where item.count > 0 {
            notes.append(item.count == 1 ? item.singular : "\(item.count) \(item.plural)")
        }
        return notes.isEmpty ? base : base + ". " + notes.joined(separator: ". ")
    }
}

enum IOSWorkspaceTextSearch {
    static func hits(
        in text: String, query: TextSearchQuery, fileLimit: Int, remaining: Int
    ) -> (hits: [IOSWorkspaceSearchHit], truncated: Bool) {
        let limit = min(max(fileLimit, 0), max(remaining, 0))
        guard limit > 0 else { return ([], remaining <= 0) }
        let found = TextSearchEngine.matches(in: text, query: query, limit: limit + 1)
        let source = text as NSString
        let hits = found.prefix(limit).enumerated().compactMap { index, match -> IOSWorkspaceSearchHit? in
            guard NSMaxRange(match.range) <= source.length else { return nil }
            return IOSWorkspaceSearchHit(
                id: "\(index):\(match.range.location):\(match.range.length)",
                range: match.range, line: match.line, preview: match.preview,
                previewMatchRange: match.previewMatchRange, matchedText: source.substring(with: match.range)
            )
        }
        return (hits, found.count > limit)
    }
}

enum IOSWorkspaceSearchHelpers {
    static func rejection(for query: TextSearchQuery, scope: IOSWorkspaceScope?) -> String? {
        if query.pattern.isEmpty {
            return scope == .directory
                ? "Search Markdown files in this folder." : "Open a folder to search across files."
        }
        if query.pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            return "The search text is too long."
        }
        if query.pattern.contains(where: \.isNewline) { return "The search text cannot contain a line break." }
        return scope == .directory ? nil : "Open a folder to search across files."
    }

    static func classify(_ error: Error) -> IOSWorkspaceSearchController.Load {
        if error is CancellationError { return .cancelled }
        if let err = error as? IOSWorkspaceSearchReadError {
            return err == .tooLarge ? .tooLarge : .unsupportedEncoding
        }
        guard let failure = error as? IOSWorkspaceFailure else { return .failed }
        switch failure {
        case .tooLarge: return .tooLarge
        case .downloading, .offline, .unavailable, .notFound: return .unavailable
        case .grantChanged, .outsideGrant: return .folderChanged
        default: return .failed
        }
    }

    static func documents(in entries: [IOSWorkspaceEntry]) -> (ready: [IOSWorkspaceEntry], unavailable: Int) {
        var ready: [IOSWorkspaceEntry] = []
        var unavailable = 0
        func walk(_ list: [IOSWorkspaceEntry]) {
            for entry in list {
                if case .document = entry.kind {
                    switch entry.availability {
                    case .available: ready.append(entry)
                    case .downloading, .offline, .unavailable: unavailable += 1
                    case .removed: break
                    }
                } else { walk(entry.children) }
            }
        }
        walk(entries)
        ready.sort { $0.location.relativePath < $1.location.relativePath }
        return (ready, unavailable)
    }

    static func sameFile(_ lhs: IOSWorkspaceSearchOpenDocument, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }

    static func section(
        _ entry: IOSWorkspaceEntry, hits found: [IOSWorkspaceSearchHit],
        truncated: Bool, seenPaths: inout [String: Int]
    ) -> IOSWorkspaceSearchSection {
        let path = entry.location.relativePath.isEmpty ? "Untitled" : entry.location.relativePath
        let ordinal = seenPaths[path, default: 0]
        seenPaths[path] = ordinal + 1
        let identity = ordinal == 0 ? path : "\(path)#\(ordinal)"
        let hits = found.enumerated().map { idx, hit in
            IOSWorkspaceSearchHit(
                id: "\(identity)#\(idx)#\(hit.range.location)", range: hit.range, line: hit.line,
                preview: hit.preview, previewMatchRange: hit.previewMatchRange, matchedText: hit.matchedText
            )
        }
        return IOSWorkspaceSearchSection(
            id: identity, relativePath: path, location: entry.location, hits: hits, truncated: truncated
        )
    }
}

/// Bounded text of files read by earlier searches, keyed by grant generation and path.
/// Only successful reads and size or encoding refusals are kept; anything else retries.
struct IOSWorkspaceSearchReadCache {
    static let maximumBytes = 32 * 1024 * 1024

    struct Key: Hashable {
        let workspace: UUID
        let generation: UInt64
        let path: [UInt8]
    }

    private struct Entry {
        var load: IOSWorkspaceSearchController.Load
        var size: Int
        var tick: UInt64
    }

    private var entries: [Key: Entry] = [:]
    private var bytes = 0
    private var tick: UInt64 = 0
    /// Bumped when any entry is dropped, so a read already in flight cannot cache
    /// the text it fetched before that drop.
    private var revision: UInt64 = 0

    var count: Int {
        entries.count
    }

    var epoch: UInt64 {
        revision
    }

    mutating func removeAll() {
        entries.removeAll()
        bytes = 0
        revision &+= 1
    }

    mutating func load(_ location: IOSFileLocation) -> IOSWorkspaceSearchController.Load? {
        let key = Self.key(location.workspaceID, location.accessGeneration, location.relativePath)
        guard var entry = entries[key] else { return nil }
        tick &+= 1
        entry.tick = tick
        entries[key] = entry
        return entry.load
    }

    mutating func store(_ load: IOSWorkspaceSearchController.Load, for location: IOSFileLocation) {
        let size = if case let .text(text) = load { text.utf8.count } else { 0 }
        guard size <= Self.maximumBytes else { return }
        let key = Self.key(location.workspaceID, location.accessGeneration, location.relativePath)
        if let old = entries.removeValue(forKey: key) { bytes -= old.size }
        while bytes + size > Self.maximumBytes,
              let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key
        {
            if let removed = entries.removeValue(forKey: oldest) { bytes -= removed.size }
        }
        tick &+= 1
        entries[key] = Entry(load: load, size: size, tick: tick)
        bytes += size
    }

    /// The open document is searched from its live buffer; its disk text is dropped so a
    /// later search after switching documents reads the saved file again.
    mutating func remove(_ open: IOSWorkspaceSearchOpenDocument) {
        let workspace = open.workspaceID.rawValue
        let path = Array(open.relativePath.utf8)
        let matching = entries.keys.filter { $0.workspace == workspace && $0.path == path }
        guard !matching.isEmpty else { return }
        for key in matching {
            if let removed = entries.removeValue(forKey: key) { bytes -= removed.size }
        }
        revision &+= 1
    }

    mutating func remove(_ location: IOSFileLocation) {
        let key = Self.key(location.workspaceID, location.accessGeneration, location.relativePath)
        if let removed = entries.removeValue(forKey: key) { bytes -= removed.size }
        revision &+= 1
    }

    private static func key(_ workspace: IOSWorkspaceIdentity, _ generation: UInt64, _ path: String) -> Key {
        Key(workspace: workspace.rawValue, generation: generation, path: Array(path.utf8))
    }
}
