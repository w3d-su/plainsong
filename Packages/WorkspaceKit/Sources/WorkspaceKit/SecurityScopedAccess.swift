import Foundation
import os

public enum SecurityScopedAccess {
    public static func withAccess<T>(to url: URL, _ body: () throws -> T) rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    public static func startAccessing(_ url: URL) -> SecurityScopedResourceAccess {
        .init(url: url)
    }

    static func makeBookmark(for url: URL) throws -> Data {
        try withAccess(to: url) {
            try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    static func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale
        )
        return (url, isStale)
    }
}

public final class SecurityScopedResourceAccess: Sendable {
    public let url: URL
    private let active: OSAllocatedUnfairLock<Bool>

    fileprivate init(url: URL) {
        self.url = url
        active = OSAllocatedUnfairLock(initialState: url.startAccessingSecurityScopedResource())
    }

    deinit { stop() }

    public func stop() {
        let shouldStop = active.withLock { isActive -> Bool in
            guard isActive else { return false }
            isActive = false
            return true
        }
        if shouldStop { url.stopAccessingSecurityScopedResource() }
    }
}

public final class LastOpenedFileStore {
    public static let defaultKey = "Plainsong.LastOpenedFileBookmark"
    private let defaults: UserDefaults
    private let key: String

    public init(userDefaults: UserDefaults = .standard, key: String = defaultKey) {
        (defaults, self.key) = (userDefaults, key)
    }

    public func save(_ url: URL) throws {
        try defaults.set(SecurityScopedAccess.makeBookmark(for: url), forKey: key)
    }

    public func restore() throws -> URL? {
        guard let data = defaults.data(forKey: key) else { return nil }
        let (url, isStale) = try SecurityScopedAccess.resolveBookmark(data)
        if isStale { try? save(url) }
        return url
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }
}

public final class RecentItemStore {
    public static let defaultKey = "Plainsong.RecentItemBookmarks"

    /// A resolved bookmark and whether the system asked for fresh bookmark data.
    struct Resolution {
        let url: URL
        let isStale: Bool
    }

    struct StoredRecentItem: Codable, Equatable {
        let bookmarkData: Data
        let canonicalPath: String?
        init(bookmarkData: Data, canonicalPath: String? = nil) {
            (self.bookmarkData, self.canonicalPath) = (bookmarkData, canonicalPath)
        }
    }

    private let defaults: UserDefaults
    private let key: String
    private let maximumItems: Int
    private let resolveBookmark: (Data) throws -> Resolution
    private let makeBookmark: (URL) throws -> Data

    public convenience init(userDefaults: UserDefaults = .standard, key: String = defaultKey, maximumItems: Int = 10) {
        self.init(
            userDefaults: userDefaults, key: key, maximumItems: maximumItems,
            resolveBookmark: {
                let res = try SecurityScopedAccess.resolveBookmark($0)
                return .init(
                    url: res.url,
                    isStale: res.isStale
                )
            },
            makeBookmark: SecurityScopedAccess.makeBookmark
        )
    }

    init(
        userDefaults: UserDefaults, key: String, maximumItems: Int,
        resolveBookmark: @escaping (Data) throws -> Resolution, makeBookmark: @escaping (URL) throws -> Data
    ) {
        (defaults, self.key, self.maximumItems) = (userDefaults, key, maximumItems)
        (self.resolveBookmark, self.makeBookmark) = (resolveBookmark, makeBookmark)
    }

    public func save(_ url: URL) throws {
        let data = try makeBookmark(url), target = Self.canonicalPath(url)
        var items = loadItems()
        items.removeAll { item in
            item.canonicalPath == target
                || (try? resolveBookmark(item.bookmarkData).url).map(Self.canonicalPath) == target
        }
        items.insert(.init(bookmarkData: data, canonicalPath: target), at: 0)
        if items.count > maximumItems { items.removeLast(items.count - maximumItems) }
        try defaults.set(JSONEncoder().encode(items), forKey: key)
    }

    /// The recent items that resolve now, newest first.
    ///
    /// Each bookmark resolves on its own: one that cannot (a file on an unplugged drive)
    /// is skipped for this call but kept in storage, so it returns once its volume does.
    /// A stale bookmark is replaced with fresh data when that can be made.
    public func restore() throws -> [URL] {
        let stored = loadItems()
        var items: [StoredRecentItem] = []
        var urls: [URL] = []
        var paths: Set<String> = []
        for item in stored {
            guard let resolution = try? resolveBookmark(item.bookmarkData) else {
                items.append(item)
                continue
            }
            // Two bookmarks can lead to one file after it was renamed outside the app.
            let path = Self.canonicalPath(resolution.url)
            guard paths.insert(path).inserted else { continue }
            urls.append(resolution.url)
            let fresh = resolution.isStale ? try? makeBookmark(resolution.url) : nil
            items.append(.init(bookmarkData: fresh ?? item.bookmarkData, canonicalPath: path))
        }
        if items != stored { try? defaults.set(JSONEncoder().encode(items), forKey: key) }
        return urls
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }

    private func loadItems() -> [StoredRecentItem] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([StoredRecentItem].self, from: $0) } ?? []
    }

    private static func canonicalPath(_ url: URL) -> String {
        WorkspaceRootContainment.normalizedDirectoryPath(
            url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
    }
}
