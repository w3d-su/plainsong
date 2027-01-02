import Foundation
import Synchronization
import WorkspaceCore

/// iOS bookmark and security-scope ports.
/// Resolution uses `withoutImplicitStartAccessing` so this service pairs `startAccessingSecurityScopedResource`.
struct IOSSystemSecurityScopePort: IOSSecurityScopePort {
    func begin(url: URL, provenance: IOSAccessProvenance) -> IOSScopeAdmission {
        if url.startAccessingSecurityScopedResource() {
            return .started
        }
        let path = url.path(percentEncoded: false)
        switch provenance {
        case .appContainer:
            return FileManager.default.fileExists(atPath: path) ? .reachableWithoutNewScope : .denied
        case .userSelection, .bookmarkRestore:
            return FileManager.default.isReadableFile(atPath: path) ? .reachableWithoutNewScope : .denied
        }
    }

    func end(url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

struct IOSSystemBookmarkPort: IOSBookmarkPort {
    func bookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw IOSWorkspaceFailureMapping.map(error)
        }
    }

    func resolve(_ bookmark: Data) throws -> IOSBookmarkResolution {
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return .resolved(url, isStale: isStale)
        } catch {
            return IOSBookmarkResolution(url: nil, isStale: false, failure: IOSWorkspaceFailureMapping.map(error))
        }
    }
}

/// File-system identifiers on iOS are not File Provider item IDs, so root identity stays unknown.
struct IOSSystemProviderIdentityPort: IOSProviderIdentityPort {
    func identity(for _: URL, relativePath _: String) -> Data? {
        nil
    }
}

/// In-memory cached UserDefaults recents store avoiding repeated JSON decodes per open/restore.
final class IOSUserDefaultsRecentStore: IOSRecentWorkspaceStoring, @unchecked Sendable {
    static let defaultKey = "Plainsong.IOSRecentWorkspaceGrants"

    private let defaults: UserDefaults
    private let key: String
    private let cache = Mutex<[IOSStoredRecentWorkspace]?>(nil)

    init(defaults: UserDefaults, key: String = IOSUserDefaultsRecentStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> [IOSStoredRecentWorkspace] {
        cache.withLock { cached in
            if let cached { return cached }
            guard let data = defaults.data(forKey: key),
                  let decoded = try? JSONDecoder().decode([IOSStoredRecentWorkspace].self, from: data)
            else {
                cached = []
                return []
            }
            cached = decoded
            return decoded
        }
    }

    func save(_ items: [IOSStoredRecentWorkspace]) {
        cache.withLock { cached in
            cached = items
            guard let data = try? JSONEncoder().encode(items) else { return }
            defaults.set(data, forKey: key)
        }
    }
}

/// Presents the granted root and forwards provider callbacks as notices.
final class IOSSystemWorkspaceWatcher: IOSWorkspaceChangeWatching, @unchecked Sendable {
    private let presenters = Mutex<[UUID: IOSRootFilePresenter]>([:])

    func start(
        root: URL,
        identity: IOSWorkspaceIdentity,
        sink: @escaping @Sendable (IOSExternalWorkspaceNotice) -> Void
    ) {
        let presenter = IOSRootFilePresenter(root: root, sink: sink)
        let previous = presenters.withLock { $0.updateValue(presenter, forKey: identity.rawValue) }
        if let previous {
            NSFileCoordinator.removeFilePresenter(previous)
        }
        NSFileCoordinator.addFilePresenter(presenter)
    }

    func stop(identity: IOSWorkspaceIdentity) {
        let presenter = presenters.withLock { $0.removeValue(forKey: identity.rawValue) }
        if let presenter {
            NSFileCoordinator.removeFilePresenter(presenter)
        }
    }
}

final class IOSRootFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let root: URL
    /// `root` with its symlinks resolved, once. Callbacks may spell child URLs through
    /// either form of a symlinked prefix, such as `/private/var/mobile/…` on a device.
    let resolvedRoot: URL
    let sink: @Sendable (IOSExternalWorkspaceNotice) -> Void
    let operationQueue: OperationQueue

    init(root: URL, sink: @escaping @Sendable (IOSExternalWorkspaceNotice) -> Void) {
        self.root = root
        resolvedRoot = IOSWorkspacePathAuthority.resolvedDirectory(root)
        self.sink = sink
        let queue = OperationQueue()
        queue.name = "Plainsong.IOSWorkspaceChange"
        queue.maxConcurrentOperationCount = 1
        operationQueue = queue
    }

    var presentedItemURL: URL? {
        root
    }

    var presentedItemOperationQueue: OperationQueue {
        operationQueue
    }

    func presentedItemDidChange() {
        sink(.rootChanged)
    }

    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        sink(.rootDeleted)
        completionHandler(nil)
    }

    func accommodatePresentedItemEviction(completionHandler: @escaping (Error?) -> Void) {
        sink(.offlineRoot)
        completionHandler(nil)
    }

    func presentedItemDidMove(to _: URL) {
        sink(.rootMoved)
    }

    func presentedItemDidChangeUbiquityAttributes(_: Set<URLResourceKey>) {
        sink(.rootChanged)
    }

    func presentedSubitemDidAppear(at url: URL) {
        if let relative = relativePath(for: url) { sink(.changed(relativePath: relative)) }
    }

    func presentedSubitemDidChange(at url: URL) {
        if let relative = relativePath(for: url) { sink(.changed(relativePath: relative)) }
    }

    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        let from = relativePath(for: oldURL)
        let destination = relativePath(for: newURL)
        switch (from, destination) {
        case let (source?, target?):
            sink(.moved(from: source, to: target))
        case let (source?, nil):
            sink(.deleted(relativePath: source))
        case let (nil, target?):
            sink(.changed(relativePath: target))
        case (nil, nil):
            break
        }
    }

    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        if let relative = relativePath(for: url) { sink(.deleted(relativePath: relative)) }
        completionHandler(nil)
    }

    /// Runs on `operationQueue`, so the fallback's file-system walk is off the main actor.
    private func relativePath(for url: URL) -> String? {
        IOSWorkspacePathAuthority.relativeSpelling(root: root, resolvedRoot: resolvedRoot, file: url)
    }
}

enum IOSSystemAccessPorts {
    static func make(
        recents: UserDefaults = .standard,
        recentKey: String = IOSUserDefaultsRecentStore.defaultKey,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> IOSWorkspaceAccessPorts {
        IOSWorkspaceAccessPorts(
            scope: IOSSystemSecurityScopePort(),
            bookmarks: IOSSystemBookmarkPort(),
            identity: IOSSystemProviderIdentityPort(),
            files: IOSSystemWorkspaceFilePort(),
            recents: IOSUserDefaultsRecentStore(defaults: recents, key: recentKey),
            watcher: IOSSystemWorkspaceWatcher(),
            clock: clock,
            coordinationTimeoutNanoseconds: IOSWorkspaceAccessPorts.defaultTimeoutNanoseconds
        )
    }
}
