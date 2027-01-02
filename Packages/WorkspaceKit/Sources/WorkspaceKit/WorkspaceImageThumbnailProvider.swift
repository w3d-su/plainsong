import CoreGraphics
import Darwin
import Foundation
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers

/// Downsampled thumbnail ready for a later presentation layer.
///
/// Pixel data is PNG-encoded so the value is `Sendable` and usable across App / EditorKit
/// protocol boundaries without importing WorkspaceKit or holding live `CGImage` references.
public struct WorkspaceImageThumbnail: Sendable, Equatable {
    /// PNG bytes of the downsampled bitmap (first GIF frame when the source is animated).
    public let pngData: Data
    public let pixelWidth, pixelHeight, decodedByteCost: Int
    public let resolvedWorkspaceRelativePath: String
    public let contentModificationDate: Date
    public let sourceByteCount: Int64

    public init(
        pngData: Data, pixelWidth: Int, pixelHeight: Int, resolvedWorkspaceRelativePath: String,
        contentModificationDate: Date, sourceByteCount: Int64, decodedByteCost: Int
    ) {
        (self.pngData, self.pixelWidth, self.pixelHeight) = (pngData, pixelWidth, pixelHeight)
        (self.resolvedWorkspaceRelativePath, self.contentModificationDate) = (
            resolvedWorkspaceRelativePath,
            contentModificationDate
        )
        (self.sourceByteCount, self.decodedByteCost) = (sourceByteCount, decodedByteCost)
    }
}

public enum WorkspaceImageThumbnailFailure: Error, Equatable, Sendable {
    case missingFile, unreadableFile, decodeFailed, emptyImage
}

public enum WorkspaceImageThumbnailOutcome: Sendable, Equatable {
    case ready(WorkspaceImageThumbnail), stayRaw(MarkdownImageStayRawReason), failed(WorkspaceImageThumbnailFailure)
}

/// Observable cache counters for tests and later diagnostics.
public struct WorkspaceImageThumbnailCacheStats: Sendable, Equatable {
    public var hits, misses, evictions, entryCount, totalByteCost, coalescedLoads: Int

    public init(
        hits: Int = 0, misses: Int = 0, evictions: Int = 0,
        entryCount: Int = 0, totalByteCost: Int = 0, coalescedLoads: Int = 0
    ) {
        (self.hits, self.misses, self.evictions) = (hits, misses, evictions)
        (self.entryCount, self.totalByteCost, self.coalescedLoads) = (entryCount, totalByteCost, coalescedLoads)
    }
}

/// App-facing protocol so EditorKit can consume thumbnails without importing WorkspaceKit.
public protocol WorkspaceImageThumbnailLoading: Sendable {
    func loadThumbnail(
        rootURL: URL, documentDirectoryRelativePath: String, source: String, maxPixelSize: Int
    ) async -> WorkspaceImageThumbnailOutcome
}

struct WorkspaceImageThumbnailDecodeResult: Equatable, Sendable {
    let pngData: Data
    let width, height, decodedByteCost: Int
}

enum WorkspaceImageThumbnailDecoder {
    /// Downsamples with `CGImageSource` thumbnailing. Never materializes a full-size bitmap of a
    /// huge photo; animated GIF yields only the first frame (`index: 0`).
    static func decodePNGThumbnail(
        from imageData: Data, maxPixelSize: Int
    ) throws -> WorkspaceImageThumbnailDecodeResult {
        precondition(maxPixelSize > 0, "maxPixelSize must be positive")
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            throw WorkspaceImageThumbnailFailure.unreadableFile
        }
        guard CGImageSourceGetCount(src) > 0 else { throw WorkspaceImageThumbnailFailure.emptyImage }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize, kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw WorkspaceImageThumbnailFailure.decodeFailed
        }
        guard img.width > 0, img.height > 0 else { throw WorkspaceImageThumbnailFailure.emptyImage }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw WorkspaceImageThumbnailFailure.decodeFailed
        }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { throw WorkspaceImageThumbnailFailure.decodeFailed }
        return .init(
            pngData: out as Data,
            width: img.width,
            height: img.height,
            decodedByteCost: img.width * img.height * 4
        )
    }
}

/// Bounded LRU cache keyed by resolved root + resolved path + mtime + target pixel size.
struct WorkspaceImageThumbnailCache {
    struct Key: Hashable, Sendable {
        let rootPath, relPath: WorkspacePathByteKey
        let modSec, modNSec: Int64
        let maxPixels: Int
    }

    private let byteBudget: Int
    private var entries: [Key: (thumb: WorkspaceImageThumbnail, cost: Int)] = [:]
    private var order: [Key] = []
    var stats = WorkspaceImageThumbnailCacheStats()

    init(byteBudget: Int) {
        precondition(byteBudget > 0, "Thumbnail cache budget must be positive.")
        self.byteBudget = byteBudget
    }

    /// Returns a cached thumbnail and records a hit. Does not record misses.
    mutating func lookup(_ key: Key) -> WorkspaceImageThumbnail? {
        guard let entry = entries[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        stats.hits += 1
        return entry.thumb
    }

    mutating func insert(_ thumb: WorkspaceImageThumbnail, for key: Key) {
        let cost = max(thumb.decodedByteCost, 1)
        guard cost <= byteBudget else { return }
        if let prev = entries
            .removeValue(forKey: key)
        {
            stats.totalByteCost -= prev.cost
            order.removeAll { $0 == key }
        }
        entries[key] = (thumb, cost)
        order.append(key)
        stats.totalByteCost += cost
        while stats.totalByteCost > byteBudget, let oldest = order.first {
            order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                (stats.totalByteCost, stats.evictions) = (stats.totalByteCost - removed.cost, stats.evictions + 1)
            }
        }
        (stats.entryCount, stats.totalByteCost) = (entries.count, max(0, stats.totalByteCost))
    }
}

/// Async workspace-scoped thumbnail loader; path resolution, reads, and decoding run off-actor.
public actor WorkspaceImageThumbnailProvider: WorkspaceImageThumbnailLoading {
    public static let defaultMaxPixelSize = 600, defaultCacheByteBudget = 32 * 1024 * 1024

    /// Test seams for the off-actor read and decode.
    struct Hooks: Sendable {
        static let production = Hooks()
        /// Runs immediately before the path is resolved and its file inspected.
        var willCheckPath: (@Sendable () -> Void)?
        /// Runs after the containment and policy checks, immediately before the anchored read.
        var willReadSource: (@Sendable () -> Void)?
        var decode: @Sendable (Data, Int) throws -> WorkspaceImageThumbnailDecodeResult = {
            try WorkspaceImageThumbnailDecoder.decodePNGThumbnail(from: $0, maxPixelSize: $1)
        }
    }

    private typealias DecodeOutcome = (outcome: WorkspaceImageThumbnailOutcome, key: WorkspaceImageThumbnailCache.Key?)
    private enum Lookup { case hit(WorkspaceImageThumbnail), wait(UUID, UUID, Task<DecodeOutcome, Never>) }
    private enum Preflight { case early(WorkspaceImageThumbnailOutcome), eligible(
        DecodeRequest,
        WorkspaceImageThumbnailCache.Key
    ) }

    private struct InFlight {
        let id: UUID
        let task: Task<DecodeOutcome, Never>
        var waiters: Set<UUID>
    }

    private struct DecodeRequest: Sendable {
        let rootURL, resolvedRootURL: URL
        let rootPath, relPath: String
        let maxPixels: Int

        func key(sec: Int64, nsec: Int64) -> WorkspaceImageThumbnailCache.Key {
            .init(rootPath: .init(rootPath), relPath: .init(relPath), modSec: sec, modNSec: nsec, maxPixels: maxPixels)
        }
    }

    /// One blocking read at a time. Each read holds up to 10 MiB + 1 in memory and blocks its
    /// thread on a slow volume (an iCloud placeholder, SMB); unbounded, a page of large photos
    /// would occupy every cooperative thread at once.
    private actor SourceReader {
        func read(_ req: DecodeRequest, maxBytes: Int, hooks: Hooks) throws -> WorkspaceAnchoredFileSystem.ReadResult {
            try Task.checkCancellation()
            hooks.willReadSource?()
            let loc = try WorkspaceFileSystemLocation(
                rootURL: req.resolvedRootURL, relativePath: req.relPath, securityScopedURL: req.rootURL
            )
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: loc) {
                try WorkspaceAnchoredFileSystem.read(loc, maximumByteCount: maxBytes + 1)
            }
        }
    }

    /// One path check at a time, because it blocks its thread on a slow volume too. It is apart from the reads, so
    /// a cached image does not wait for one.
    private actor PathChecker {
        /// A load cancelled while it waited its turn skips its check, so images still shown do not wait for it. It
        /// ends like a cancelled read, and no other path is tried.
        func run(_ check: @Sendable () -> Preflight) -> Preflight {
            Task.isCancelled ? .early(.failed(.unreadableFile)) : check()
        }
    }

    private let defaultMaxPixelSize: Int
    private var cache: WorkspaceImageThumbnailCache
    private var inFlight: [WorkspaceImageThumbnailCache.Key: InFlight] = [:]
    private let hooks: Hooks
    private let pathChecker = PathChecker(), sourceReader = SourceReader()

    public init(defaultMaxPixelSize: Int = defaultMaxPixelSize, cacheByteBudget: Int = defaultCacheByteBudget) {
        self.init(defaultMaxPixelSize: defaultMaxPixelSize, cacheByteBudget: cacheByteBudget, hooks: .production)
    }

    init(defaultMaxPixelSize: Int = defaultMaxPixelSize, cacheByteBudget: Int = defaultCacheByteBudget, hooks: Hooks) {
        precondition(defaultMaxPixelSize > 0 && cacheByteBudget > 0)
        (self.hooks, self.defaultMaxPixelSize, cache) = (hooks, defaultMaxPixelSize, .init(byteBudget: cacheByteBudget))
    }

    public nonisolated func loadThumbnail(
        rootURL: URL, documentDirectoryRelativePath: String, source: String, maxPixelSize: Int
    ) async -> WorkspaceImageThumbnailOutcome {
        await load(
            rootURL: rootURL, documentDirectoryRelativePath: documentDirectoryRelativePath,
            source: source, maxPixelSize: maxPixelSize > 0 ? maxPixelSize : defaultMaxPixelSize, hasDirectoryScope: true
        )
    }

    /// Loads a thumbnail when the open workspace may lack directory scope (single-file mode).
    public nonisolated func load(
        rootURL: URL?, documentDirectoryRelativePath: String, source: String,
        maxPixelSize: Int = WorkspaceImageThumbnailProvider.defaultMaxPixelSize, hasDirectoryScope: Bool
    ) async -> WorkspaceImageThumbnailOutcome {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .stayRaw(.emptySource) }
        // Reject scheme-bearing sources before any path resolution or file I/O.
        let probe = MarkdownImageWorkspaceSource(
            source: trimmed, resolvedWorkspaceRelativePath: nil, fileByteCount: nil,
            isInsideWorkspaceRoot: false, hasDirectoryScope: hasDirectoryScope
        )
        if case let .stayRaw(reason) = MarkdownImageThumbnailPolicy.eligibility(for: probe) {
            switch reason {
            case .remoteHTTPSource, .dataSource, .fileSource, .unsupportedSourceScheme, .emptySource, .noDirectoryScope:
                return .stayRaw(reason)
            default: break
            }
        }
        guard hasDirectoryScope, let rootURL else { return .stayRaw(.noDirectoryScope) }
        let access = SecurityScopedAccess.startAccessing(rootURL)
        defer { access.stop() }
        // Only a missing file moves on to the next path. Any other outcome, a path outside the
        // workspace included, is the answer.
        var outcome = WorkspaceImageThumbnailOutcome.failed(.missingFile)
        for path in MarkdownImageSourcePath.candidates(for: trimmed) where outcome == .failed(.missingFile) {
            let checked = await pathChecker.run {
                hooks.willCheckPath?()
                return Self.preflight(
                    rootURL, docDir: documentDirectoryRelativePath, source: trimmed, path: path,
                    maxPixels: maxPixelSize > 0 ? maxPixelSize : defaultMaxPixelSize
                )
            }
            switch checked {
            case let .early(result): outcome = result
            case let .eligible(req, key): outcome = await loadCoalesced(req, key: key)
            }
        }
        return outcome
    }

    public func cacheStats() -> WorkspaceImageThumbnailCacheStats {
        cache.stats
    }

    private func beginLookup(_ req: DecodeRequest, key: WorkspaceImageThumbnailCache.Key) -> Lookup {
        if let hit = cache.lookup(key) { return .hit(hit) }
        let waiterID = UUID()
        if var cur = inFlight[key] {
            cur.waiters.insert(waiterID)
            inFlight[key] = cur
            cache.stats.coalescedLoads += 1
            return .wait(cur.id, waiterID, cur.task)
        }
        cache.stats.misses += 1
        let id = UUID(), hooks = hooks, reader = sourceReader
        let task = Task { await Self.readAndDecode(req, reader: reader, hooks: hooks) }
        inFlight[key] = InFlight(id: id, task: task, waiters: [waiterID])
        return .wait(id, waiterID, task)
    }

    private func completeWaiter(
        _ key: WorkspaceImageThumbnailCache.Key,
        id: UUID,
        waiter: UUID,
        result: DecodeOutcome?
    ) {
        if let result, case let .ready(thumb) = result.outcome { cache.insert(thumb, for: result.key ?? key) }
        guard var cur = inFlight[key], cur.id == id, cur.waiters.remove(waiter) != nil else { return }
        if cur.waiters.isEmpty {
            if result == nil { cur.task.cancel() }
            inFlight[key] = nil
        } else { inFlight[key] = cur }
    }

    private nonisolated func loadCoalesced(_ req: DecodeRequest,
                                           key: WorkspaceImageThumbnailCache
                                               .Key) async -> WorkspaceImageThumbnailOutcome
    {
        switch await beginLookup(req, key: key) {
        case let .hit(thumb): .ready(thumb)
        case let .wait(id, waiter, task):
            await withTaskCancellationHandler {
                let res = await task.value
                await completeWaiter(key, id: id, waiter: waiter, result: res)
                return res.outcome
            } onCancel: { Task { await self.completeWaiter(key, id: id, waiter: waiter, result: nil) } }
        }
    }

    /// `path` is the file to look for. `source` is the Markdown it came from: the scheme is read
    /// there, so a colon that was encoded in the source stays part of the file name.
    private nonisolated static func preflight(_ root: URL, docDir: String, source: String, path: String,
                                              maxPixels: Int) -> Preflight
    {
        let contained: (url: URL, rel: String)
        do {
            let res = try WorkspaceRootContainment.containedURL(
                rootURL: root,
                baseDirectoryRelativePath: docDir,
                sourcePath: path
            )
            contained = (res.fileURL, res.workspaceRelativePath)
        } catch WorkspaceRootContainmentError.emptyRelativePath {
            return .early(.stayRaw(.emptySource))
        } catch is WorkspaceRootContainmentError {
            return .early(.stayRaw(.outsideWorkspace))
        } catch {
            return .early(.stayRaw(.unresolvedWorkspacePath))
        }
        var st = stat()
        // The path is resolved, so what is still a link leads nowhere, which is not a missing file.
        guard contained.url.path(percentEncoded: false)
            .withCStringPreservingErrno({ Darwin.fstatat(AT_FDCWD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0
        else {
            // `ENOTDIR` counts as missing: nothing can exist below a regular file.
            let isMissing = errno == ENOENT || errno == ENOTDIR
            return .early(.failed(isMissing ? .missingFile : .unreadableFile))
        }
        // Nor is a folder at this path, so `load` must not try the next path.
        guard DarwinFS.isRegularFile(st) else { return .early(.failed(.unreadableFile)) }
        let wsSource = MarkdownImageWorkspaceSource(
            source: source, resolvedWorkspaceRelativePath: contained.rel,
            fileByteCount: Int64(st.st_size), isInsideWorkspaceRoot: true, hasDirectoryScope: true
        )
        if case let .stayRaw(reason) = MarkdownImageThumbnailPolicy
            .eligibility(for: wsSource) { return .early(.stayRaw(reason)) }
        let resolvedRoot = WorkspaceRootContainment.resolvedRootURL(root)
        let req = DecodeRequest(
            rootURL: root, resolvedRootURL: resolvedRoot, rootPath: resolvedRoot.path(percentEncoded: false),
            relPath: contained.rel, maxPixels: maxPixels
        )
        return .eligible(req, req.key(sec: Int64(st.st_mtimespec.tv_sec), nsec: Int64(st.st_mtimespec.tv_nsec)))
    }

    /// Reads the image through a root-anchored, no-follow descriptor walk and decodes those
    /// bytes. Nonisolated, so the decode runs on the global executor rather than on the
    /// provider actor.
    ///
    /// The path was resolved and contained a moment ago, but a path is not a file: an entry
    /// swapped for a symlink since then is refused here instead of being followed by ImageIO.
    private nonisolated static func readAndDecode(_ req: DecodeRequest, reader: SourceReader,
                                                  hooks: Hooks) async -> DecodeOutcome
    {
        let maxBytes = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes)
        let read: WorkspaceAnchoredFileSystem.ReadResult
        do {
            read = try await reader.read(req, maxBytes: maxBytes, hooks: hooks)
        } catch WorkspaceAnchoredFileSystemError.missing {
            return (.failed(.missingFile), nil)
        } catch {
            return (.failed(.unreadableFile), nil)
        }
        guard read.data.count <= maxBytes else {
            return (
                .stayRaw(.fileTooLarge(
                    actualBytes: read.metadata.byteCount,
                    maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
                )),
                nil
            )
        }
        let meta = read.metadata
        let modDate =
            Date(timeIntervalSince1970: Double(meta.modificationSeconds) + Double(meta.modificationNanoseconds) /
                1_000_000_000)
        do {
            let dec = try hooks.decode(read.data, req.maxPixels)
            return (.ready(.init(
                pngData: dec.pngData, pixelWidth: dec.width, pixelHeight: dec.height,
                resolvedWorkspaceRelativePath: req.relPath, contentModificationDate: modDate,
                sourceByteCount: Int64(read.data.count), decodedByteCost: dec.decodedByteCost
            )), req.key(sec: meta.modificationSeconds, nsec: meta.modificationNanoseconds))
        } catch let failure as WorkspaceImageThumbnailFailure {
            return (.failed(failure), nil)
        } catch {
            return (.failed(.decodeFailed), nil)
        }
    }
}
