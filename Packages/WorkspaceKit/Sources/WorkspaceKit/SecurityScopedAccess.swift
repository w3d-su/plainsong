import Foundation

public enum SecurityScopedAccess {
    public static func withAccess<T>(to url: URL, _ body: () throws -> T) rethrows -> T {
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try body()
    }

    public static func startAccessing(_ url: URL) -> SecurityScopedResourceAccess {
        SecurityScopedResourceAccess(url: url)
    }
}

public final class SecurityScopedResourceAccess: @unchecked Sendable {
    public let url: URL

    private let didStartAccessing: Bool
    private let lock = NSLock()
    private var isStopped = false

    fileprivate init(url: URL) {
        self.url = url
        didStartAccessing = url.startAccessingSecurityScopedResource()
    }

    deinit {
        stop()
    }

    public func stop() {
        let shouldStop: Bool = lock.withLock {
            guard didStartAccessing, !isStopped else { return false }
            isStopped = true
            return true
        }
        if shouldStop {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

public final class LastOpenedFileStore {
    public static let defaultKey = "Plainsong.LastOpenedFileBookmark"

    private let userDefaults: UserDefaults
    private let key: String

    public init(userDefaults: UserDefaults = .standard, key: String = LastOpenedFileStore.defaultKey) {
        self.userDefaults = userDefaults
        self.key = key
    }

    public func save(_ url: URL) throws {
        let bookmarkData = try SecurityScopedAccess.withAccess(to: url) {
            try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        userDefaults.set(bookmarkData, forKey: key)
    }

    public func restore() throws -> URL? {
        guard let bookmarkData = userDefaults.data(forKey: key) else { return nil }
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        if isStale {
            try? save(url)
        }
        return url
    }

    public func clear() {
        userDefaults.removeObject(forKey: key)
    }
}

public final class RecentItemStore {
    public static let defaultKey = "Plainsong.RecentItemBookmarks"

    struct Resolution {
        let url: URL
        let isStale: Bool
    }

    struct StoredRecentItem: Codable, Equatable {
        let bookmarkData: Data
        let canonicalPath: String?

        init(bookmarkData: Data, canonicalPath: String? = nil) {
            self.bookmarkData = bookmarkData
            self.canonicalPath = canonicalPath
        }
    }

    private let userDefaults: UserDefaults
    private let key: String
    private let maximumItems: Int
    private let resolveBookmark: (Data) throws -> Resolution
    private let makeBookmark: (URL) throws -> Data
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public convenience init(
        userDefaults: UserDefaults = .standard,
        key: String = RecentItemStore.defaultKey,
        maximumItems: Int = 10
    ) {
        self.init(
            userDefaults: userDefaults,
            key: key,
            maximumItems: maximumItems,
            resolveBookmark: RecentItemStore.resolveSecurityScopedBookmark,
            makeBookmark: RecentItemStore.makeSecurityScopedBookmark
        )
    }

    init(
        userDefaults: UserDefaults,
        key: String,
        maximumItems: Int,
        resolveBookmark: @escaping (Data) throws -> Resolution,
        makeBookmark: @escaping (URL) throws -> Data
    ) {
        self.userDefaults = userDefaults
        self.key = key
        self.maximumItems = maximumItems
        self.resolveBookmark = resolveBookmark
        self.makeBookmark = makeBookmark
    }

    public func save(_ url: URL) throws {
        let bookmarkData = try makeBookmark(url)
        let targetPath = Self.canonicalPath(for: url)
        var storedItems = loadStoredItems()
        storedItems.removeAll { storedItem in
            if let cachedPath = storedItem.canonicalPath {
                return cachedPath == targetPath
            }
            guard let resolved = try? resolveBookmark(storedItem.bookmarkData).url else { return false }
            return Self.canonicalPath(for: resolved) == targetPath
        }
        storedItems.insert(StoredRecentItem(bookmarkData: bookmarkData, canonicalPath: targetPath), at: 0)
        if storedItems.count > maximumItems {
            storedItems.removeLast(storedItems.count - maximumItems)
        }
        try persist(storedItems)
    }

    public func restore() throws -> [URL] {
        var storedItems = loadStoredItems()
        var urls: [URL] = []
        var updated = false
        for index in storedItems.indices {
            guard let resolution = try? resolveBookmark(storedItems[index].bookmarkData) else { continue }
            urls.append(resolution.url)
            let path = Self.canonicalPath(for: resolution.url)
            if resolution.isStale, let fresh = try? makeBookmark(resolution.url) {
                storedItems[index] = StoredRecentItem(bookmarkData: fresh, canonicalPath: path)
                updated = true
            } else if storedItems[index].canonicalPath == nil {
                storedItems[index] = StoredRecentItem(
                    bookmarkData: storedItems[index].bookmarkData,
                    canonicalPath: path
                )
                updated = true
            }
        }
        if updated {
            try? persist(storedItems)
        }
        return urls
    }

    public func clear() {
        userDefaults.removeObject(forKey: key)
    }

    private func loadStoredItems() -> [StoredRecentItem] {
        guard let data = userDefaults.data(forKey: key),
              let items = try? decoder.decode([StoredRecentItem].self, from: data)
        else { return [] }
        return items
    }

    private func persist(_ items: [StoredRecentItem]) throws {
        try userDefaults.set(encoder.encode(items), forKey: key)
    }

    private static func canonicalPath(for url: URL) -> String {
        WorkspaceRootContainment.normalizedDirectoryPath(
            url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
    }

    private static func makeSecurityScopedBookmark(for url: URL) throws -> Data {
        try SecurityScopedAccess.withAccess(to: url) {
            try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    private static func resolveSecurityScopedBookmark(_ bookmarkData: Data) throws -> Resolution {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        return Resolution(url: url, isStale: isStale)
    }
}
