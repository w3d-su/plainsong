import Foundation

public struct WorkspaceSessionEviction: Sendable, Equatable {
    public let url: URL
    public let requiresSave: Bool
    public init(url: URL, requiresSave: Bool) {
        (self.url, self.requiresSave) = (url, requiresSave)
    }
}

public enum WorkspaceSessionRelocationError: Error, Sendable, Equatable {
    case sourceMissing(URL), destinationOccupied(URL)
}

public struct WorkspaceSessionLRUPolicy: Sendable, Equatable {
    public let limit: Int
    private var dirtyByURL: [URL: Bool] = [:]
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
        _ url: URL, isDirty: Bool, protectedURLs: Set<URL> = [], installedURLs: Set<URL> = []
    ) -> [WorkspaceSessionEviction] {
        dirtyByURL[url] = isDirty
        leastRecentURLs.removeAll { $0 == url }
        leastRecentURLs.append(url)
        return trim(protectedURLs: protectedURLs.union([url]), installedURLs: installedURLs)
    }

    public mutating func updateDirtyState(for url: URL, isDirty: Bool) {
        if dirtyByURL[url] != nil { dirtyByURL[url] = isDirty }
    }

    public func dirtyState(for url: URL) -> Bool? {
        dirtyByURL[url]
    }

    public mutating func remove(_ url: URL) {
        dirtyByURL[url] = nil
        leastRecentURLs.removeAll { $0 == url }
    }

    /// Rekeys an existing warm-session entry without changing dirty state or recency.
    ///
    /// Destination ownership is exclusive. Failing before either collection is changed keeps
    /// the policy suitable for the App's larger all-or-nothing session relocation transaction.
    public mutating func relocate(from sourceURL: URL, to destinationURL: URL) throws {
        guard let isDirty = dirtyByURL[sourceURL]
        else { throw WorkspaceSessionRelocationError.sourceMissing(sourceURL) }
        guard sourceURL != destinationURL else { return }
        guard dirtyByURL[destinationURL] == nil else {
            throw WorkspaceSessionRelocationError.destinationOccupied(destinationURL)
        }
        guard let idx = leastRecentURLs.firstIndex(of: sourceURL) else {
            preconditionFailure("Workspace session LRU entry has no recency record")
        }
        (dirtyByURL[sourceURL], dirtyByURL[destinationURL], leastRecentURLs[idx]) = (nil, isDirty, destinationURL)
    }

    public mutating func trim(
        protectedURLs: Set<URL> = [], installedURLs: Set<URL> = []
    ) -> [WorkspaceSessionEviction] {
        var out: [WorkspaceSessionEviction] = []
        var count = leastRecentURLs.reduce(into: 0) { if !installedURLs.contains($1) { $0 += 1 } }
        while count > limit,
              let idx = leastRecentURLs
                  .firstIndex(where: { !installedURLs.contains($0) && !protectedURLs.contains($0) })
        {
            let url = leastRecentURLs.remove(at: idx)
            out.append(.init(url: url, requiresSave: dirtyByURL.removeValue(forKey: url) == true))
            count -= 1
        }
        return out
    }
}
