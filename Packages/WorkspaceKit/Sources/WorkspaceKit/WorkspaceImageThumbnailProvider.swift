import Darwin
import Foundation
import MarkdownCore

/// Async workspace-scoped thumbnail loader for Markdown image sources.
///
/// The actor owns only the cache and in-flight coalescing table; path resolution, preflight
/// stat, anchored reads, and ImageIO decoding all run off the actor.
public actor WorkspaceImageThumbnailProvider: WorkspaceImageThumbnailLoading {
    public static let defaultMaxPixelSize = 600
    public static let defaultCacheByteBudget = 32 * 1024 * 1024

    private struct InFlightEntry {
        let id: UUID
        let task: Task<DecodeOutcome, Never>
        var waiters: Set<UUID>
    }

    private let defaultMaxPixelSize: Int
    private var cache: WorkspaceImageThumbnailCache
    private var inFlight: [WorkspaceImageThumbnailCache.Key: InFlightEntry] = [:]
    private let hooks: Hooks
    private let sourceReader = SourceReader()

    struct Hooks: Sendable {
        static let production = Hooks()
        var willReadSource: (@Sendable () -> Void)?
        var decode: @Sendable (Data, Int) throws -> WorkspaceImageThumbnailDecodeResult = {
            try WorkspaceImageThumbnailDecoder.decodePNGThumbnail(from: $0, maxPixelSize: $1)
        }
    }

    public init(
        defaultMaxPixelSize: Int = WorkspaceImageThumbnailProvider.defaultMaxPixelSize,
        cacheByteBudget: Int = WorkspaceImageThumbnailProvider.defaultCacheByteBudget
    ) {
        self.init(
            defaultMaxPixelSize: defaultMaxPixelSize,
            cacheByteBudget: cacheByteBudget,
            hooks: .production
        )
    }

    init(
        defaultMaxPixelSize: Int = WorkspaceImageThumbnailProvider.defaultMaxPixelSize,
        cacheByteBudget: Int = WorkspaceImageThumbnailProvider.defaultCacheByteBudget,
        hooks: Hooks
    ) {
        precondition(defaultMaxPixelSize > 0)
        precondition(cacheByteBudget > 0)
        self.hooks = hooks
        self.defaultMaxPixelSize = defaultMaxPixelSize
        cache = WorkspaceImageThumbnailCache(byteBudget: cacheByteBudget)
    }

    public nonisolated func loadThumbnail(
        rootURL: URL,
        documentDirectoryRelativePath: String,
        source: String,
        maxPixelSize: Int
    ) async -> WorkspaceImageThumbnailOutcome {
        let pixelBound = maxPixelSize > 0 ? maxPixelSize : defaultMaxPixelSize
        return await load(
            rootURL: rootURL,
            documentDirectoryRelativePath: documentDirectoryRelativePath,
            source: source,
            maxPixelSize: pixelBound,
            hasDirectoryScope: true
        )
    }

    public nonisolated func load(
        rootURL: URL?,
        documentDirectoryRelativePath: String,
        source: String,
        maxPixelSize: Int = WorkspaceImageThumbnailProvider.defaultMaxPixelSize,
        hasDirectoryScope: Bool
    ) async -> WorkspaceImageThumbnailOutcome {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .stayRaw(.emptySource) }

        let probe = MarkdownImageWorkspaceSource(
            source: trimmed,
            resolvedWorkspaceRelativePath: nil,
            fileByteCount: nil,
            isInsideWorkspaceRoot: false,
            hasDirectoryScope: hasDirectoryScope
        )
        if case let .stayRaw(reason) = MarkdownImageThumbnailPolicy.eligibility(for: probe) {
            switch reason {
            case .remoteHTTPSource, .dataSource, .fileSource, .unsupportedSourceScheme,
                 .emptySource, .noDirectoryScope:
                return .stayRaw(reason)
            default:
                break
            }
        }
        guard hasDirectoryScope, let rootURL else { return .stayRaw(.noDirectoryScope) }

        let pixelBound = maxPixelSize > 0 ? maxPixelSize : defaultMaxPixelSize
        let access = SecurityScopedAccess.startAccessing(rootURL)
        defer { access.stop() }

        let preflight = Self.resolveAndPreflight(
            rootURL: rootURL,
            documentDirectoryRelativePath: documentDirectoryRelativePath,
            source: trimmed,
            maxPixelSize: pixelBound
        )
        switch preflight {
        case let .early(outcome):
            return outcome
        case let .eligible(request, cacheKey):
            return await loadCoalesced(request: request, cacheKey: cacheKey)
        }
    }

    public func cacheStats() -> WorkspaceImageThumbnailCacheStats {
        cache.snapshotStats
    }

    // MARK: - Actor-isolated coalescing & cache

    private enum LookupOrTask {
        case hit(WorkspaceImageThumbnail)
        case wait(id: UUID, waiterID: UUID, task: Task<DecodeOutcome, Never>)
    }

    private func beginLookupOrInFlight(
        request: DecodeRequest,
        cacheKey: WorkspaceImageThumbnailCache.Key
    ) -> LookupOrTask {
        if let cached = cache.lookup(cacheKey) {
            return .hit(cached)
        }
        let waiterID = UUID()
        if var existing = inFlight[cacheKey] {
            existing.waiters.insert(waiterID)
            inFlight[cacheKey] = existing
            cache.recordCoalescedLoad()
            return .wait(id: existing.id, waiterID: waiterID, task: existing.task)
        }
        cache.recordMiss()
        let entryID = UUID()
        let hooks = hooks
        let reader = sourceReader
        let task = Task {
            await Self.readAndDecode(request, reader: reader, hooks: hooks)
        }
        inFlight[cacheKey] = InFlightEntry(id: entryID, task: task, waiters: [waiterID])
        return .wait(id: entryID, waiterID: waiterID, task: task)
    }

    private func completeWaiter(
        for cacheKey: WorkspaceImageThumbnailCache.Key,
        entryID: UUID,
        waiterID: UUID,
        result: DecodeOutcome?
    ) {
        if let result, case let .ready(thumbnail) = result.outcome {
            let finalKey = result.actualCacheKey ?? cacheKey
            cache.insert(thumbnail, for: finalKey)
        }
        guard var existing = inFlight[cacheKey], existing.id == entryID else { return }
        guard existing.waiters.remove(waiterID) != nil else { return }
        if existing.waiters.isEmpty {
            if result == nil {
                existing.task.cancel()
            }
            inFlight[cacheKey] = nil
        } else {
            inFlight[cacheKey] = existing
        }
    }

    private nonisolated func loadCoalesced(
        request: DecodeRequest,
        cacheKey: WorkspaceImageThumbnailCache.Key
    ) async -> WorkspaceImageThumbnailOutcome {
        let lookup = await beginLookupOrInFlight(request: request, cacheKey: cacheKey)
        switch lookup {
        case let .hit(thumbnail):
            return .ready(thumbnail)
        case let .wait(entryID, waiterID, task):
            return await withTaskCancellationHandler {
                let decoded = await task.value
                await completeWaiter(for: cacheKey, entryID: entryID, waiterID: waiterID, result: decoded)
                return decoded.outcome
            } onCancel: {
                Task { await self.completeWaiter(for: cacheKey, entryID: entryID, waiterID: waiterID, result: nil) }
            }
        }
    }
}

private extension WorkspaceImageThumbnailProvider {
    struct DecodeRequest: Sendable {
        let rootURL: URL
        let resolvedRootURL: URL
        let resolvedRootPath: String
        let workspaceRelativePath: String
        let maxPixelSize: Int
    }

    struct DecodeOutcome: Sendable {
        let outcome: WorkspaceImageThumbnailOutcome
        let actualCacheKey: WorkspaceImageThumbnailCache.Key?
    }

    enum PreflightResult {
        case early(WorkspaceImageThumbnailOutcome)
        case eligible(DecodeRequest, WorkspaceImageThumbnailCache.Key)
    }

    actor SourceReader {
        func read(
            _ request: DecodeRequest,
            maximumByteCount: Int,
            hooks: Hooks
        ) throws -> WorkspaceAnchoredFileSystem.ReadResult {
            try Task.checkCancellation()
            hooks.willReadSource?()
            let location = try WorkspaceFileSystemLocation(
                rootURL: request.resolvedRootURL,
                relativePath: request.workspaceRelativePath,
                securityScopedURL: request.rootURL
            )
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
                try WorkspaceAnchoredFileSystem.read(location, maximumByteCount: maximumByteCount + 1)
            }
        }
    }

    private enum ResolvedSource {
        case resolved(fileURL: URL, workspaceRelativePath: String)
        case early(WorkspaceImageThumbnailOutcome)
    }

    nonisolated static func resolveAndPreflight(
        rootURL: URL,
        documentDirectoryRelativePath: String,
        source: String,
        maxPixelSize: Int
    ) -> PreflightResult {
        let resolved: (fileURL: URL, workspaceRelativePath: String)
        switch resolveContainedSource(
            rootURL: rootURL,
            documentDirectoryRelativePath: documentDirectoryRelativePath,
            source: source
        ) {
        case let .resolved(fileURL, workspaceRelativePath):
            resolved = (fileURL, workspaceRelativePath)
        case let .early(outcome):
            return .early(outcome)
        }

        var st = stat()
        let filePath = resolved.fileURL.path(percentEncoded: false)
        guard filePath.withCStringPreservingErrno({ Darwin.fstatat(AT_FDCWD, $0, &st, 0) }) == 0,
              DarwinFS.isRegularFile(st)
        else {
            return .early(.failed(.missingFile))
        }
        let workspaceSource = MarkdownImageWorkspaceSource(
            source: source,
            resolvedWorkspaceRelativePath: resolved.workspaceRelativePath,
            fileByteCount: Int64(st.st_size),
            isInsideWorkspaceRoot: true,
            hasDirectoryScope: true
        )
        if case let .stayRaw(reason) = MarkdownImageThumbnailPolicy.eligibility(for: workspaceSource) {
            return .early(.stayRaw(reason))
        }

        let resolvedRoot = WorkspaceRootContainment.resolvedRootURL(rootURL)
        let resolvedRootPath = resolvedRoot.path(percentEncoded: false)
        let cacheKey = WorkspaceImageThumbnailCache.Key(
            resolvedRootPath: resolvedRootPath,
            resolvedWorkspaceRelativePath: resolved.workspaceRelativePath,
            modificationSeconds: Int64(st.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(st.st_mtimespec.tv_nsec),
            maxPixelSize: maxPixelSize
        )
        let request = DecodeRequest(
            rootURL: rootURL,
            resolvedRootURL: resolvedRoot,
            resolvedRootPath: resolvedRootPath,
            workspaceRelativePath: resolved.workspaceRelativePath,
            maxPixelSize: maxPixelSize
        )
        return .eligible(request, cacheKey)
    }

    private nonisolated static func resolveContainedSource(
        rootURL: URL,
        documentDirectoryRelativePath: String,
        source: String
    ) -> ResolvedSource {
        do {
            let contained = try WorkspaceRootContainment.containedURL(
                rootURL: rootURL,
                baseDirectoryRelativePath: documentDirectoryRelativePath,
                sourcePath: source
            )
            return .resolved(fileURL: contained.fileURL, workspaceRelativePath: contained.workspaceRelativePath)
        } catch let error as WorkspaceRootContainmentError {
            switch error {
            case .absolutePath, .traversal, .symlinkEscape, .fileOutsideRoot:
                return .early(.stayRaw(.outsideWorkspace))
            case .emptyRelativePath:
                return .early(.stayRaw(.emptySource))
            }
        } catch {
            return .early(.stayRaw(.unresolvedWorkspacePath))
        }
    }

    nonisolated static func readAndDecode(
        _ request: DecodeRequest,
        reader: SourceReader,
        hooks: Hooks
    ) async -> DecodeOutcome {
        let maximumByteCount = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes)
        let read: WorkspaceAnchoredFileSystem.ReadResult
        do {
            read = try await reader.read(request, maximumByteCount: maximumByteCount, hooks: hooks)
        } catch WorkspaceAnchoredFileSystemError.missing {
            return DecodeOutcome(outcome: .failed(.missingFile), actualCacheKey: nil)
        } catch {
            return DecodeOutcome(outcome: .failed(.unreadableFile), actualCacheKey: nil)
        }
        guard read.data.count <= maximumByteCount else {
            return DecodeOutcome(
                outcome: .stayRaw(.fileTooLarge(
                    actualBytes: read.metadata.byteCount,
                    maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
                )),
                actualCacheKey: nil
            )
        }

        // Sample modification time from the exact descriptor that supplied the decoded bytes.
        let modDate = Date(
            timeIntervalSince1970: Double(read.metadata.modificationSeconds)
                + Double(read.metadata.modificationNanoseconds) / 1_000_000_000
        )
        let actualKey = WorkspaceImageThumbnailCache.Key(
            resolvedRootPath: request.resolvedRootPath,
            resolvedWorkspaceRelativePath: request.workspaceRelativePath,
            modificationSeconds: read.metadata.modificationSeconds,
            modificationNanoseconds: read.metadata.modificationNanoseconds,
            maxPixelSize: request.maxPixelSize
        )

        do {
            let decoded = try hooks.decode(read.data, request.maxPixelSize)
            return DecodeOutcome(
                outcome: .ready(WorkspaceImageThumbnail(
                    pngData: decoded.pngData,
                    pixelWidth: decoded.width,
                    pixelHeight: decoded.height,
                    resolvedWorkspaceRelativePath: request.workspaceRelativePath,
                    contentModificationDate: modDate,
                    sourceByteCount: Int64(read.data.count),
                    decodedByteCost: decoded.decodedByteCost
                )),
                actualCacheKey: actualKey
            )
        } catch let failure as WorkspaceImageThumbnailFailure {
            return DecodeOutcome(outcome: .failed(failure), actualCacheKey: nil)
        } catch {
            return DecodeOutcome(outcome: .failed(.decodeFailed), actualCacheKey: nil)
        }
    }
}
