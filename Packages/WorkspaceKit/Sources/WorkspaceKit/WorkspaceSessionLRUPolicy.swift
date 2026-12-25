import Foundation

public struct WorkspaceSessionEviction: Sendable, Equatable {
    public let url: URL
    public let requiresSave: Bool

    public init(url: URL, requiresSave: Bool) {
        self.url = url
        self.requiresSave = requiresSave
    }
}

public enum WorkspaceSessionRelocationError: Error, Sendable, Equatable {
    case sourceMissing(URL)
    case destinationOccupied(URL)
}

public struct WorkspaceSessionLRUPolicy: Sendable, Equatable {
    public let limit: Int

    private var entries: [URL: Entry] = [:]
    private var leastRecentURLs: [URL] = []

    public var warmURLsInLeastRecentOrder: [URL] {
        leastRecentURLs
    }

    public init(limit: Int = 8) {
        precondition(limit > 0, "Workspace session cache limit must be positive.")
        self.limit = limit
    }

    @discardableResult
    public mutating func access(
        _ url: URL,
        isDirty: Bool,
        protectedURLs: Set<URL> = [],
        installedURLs: Set<URL> = []
    ) -> [WorkspaceSessionEviction] {
        entries[url] = Entry(isDirty: isDirty)
        refreshRecency(for: url)
        var effectiveProtected = protectedURLs
        // Accessing an entry must never immediately evict that same entry when protected entries fill `limit`.
        effectiveProtected.insert(url)
        return enforceLimit(protectedURLs: effectiveProtected, installedURLs: installedURLs)
    }

    public mutating func updateDirtyState(for url: URL, isDirty: Bool) {
        guard entries[url] != nil else { return }
        entries[url] = Entry(isDirty: isDirty)
    }

    public func dirtyState(for url: URL) -> Bool? {
        entries[url]?.isDirty
    }

    public mutating func remove(_ url: URL) {
        entries[url] = nil
        leastRecentURLs.removeAll { $0 == url }
    }

    public mutating func relocate(from sourceURL: URL, to destinationURL: URL) throws {
        guard let entry = entries[sourceURL] else {
            throw WorkspaceSessionRelocationError.sourceMissing(sourceURL)
        }
        guard sourceURL != destinationURL else { return }
        guard entries[destinationURL] == nil else {
            throw WorkspaceSessionRelocationError.destinationOccupied(destinationURL)
        }
        guard let recencyIndex = leastRecentURLs.firstIndex(of: sourceURL) else {
            preconditionFailure("Workspace session LRU entry has no recency record")
        }

        entries[sourceURL] = nil
        entries[destinationURL] = entry
        leastRecentURLs[recencyIndex] = destinationURL
    }

    public mutating func trim(
        protectedURLs: Set<URL> = [],
        installedURLs: Set<URL> = []
    ) -> [WorkspaceSessionEviction] {
        enforceLimit(protectedURLs: protectedURLs, installedURLs: installedURLs)
    }

    private mutating func refreshRecency(for url: URL) {
        leastRecentURLs.removeAll { $0 == url }
        leastRecentURLs.append(url)
    }

    private mutating func enforceLimit(
        protectedURLs: Set<URL>,
        installedURLs: Set<URL>
    ) -> [WorkspaceSessionEviction] {
        var evictions: [WorkspaceSessionEviction] = []
        while countableSessionCount(excluding: installedURLs) > limit {
            guard let evictionIndex = leastRecentURLs.firstIndex(where: { url in
                !installedURLs.contains(url) && !protectedURLs.contains(url)
            }) else {
                break
            }
            let evicted = leastRecentURLs.remove(at: evictionIndex)
            let entry = entries.removeValue(forKey: evicted)
            evictions.append(WorkspaceSessionEviction(url: evicted, requiresSave: entry?.isDirty == true))
        }
        return evictions
    }

    private func countableSessionCount(excluding installedURLs: Set<URL>) -> Int {
        leastRecentURLs.reduce(into: 0) { count, url in
            if !installedURLs.contains(url) { count += 1 }
        }
    }

    private struct Entry: Equatable {
        let isDirty: Bool
    }
}
