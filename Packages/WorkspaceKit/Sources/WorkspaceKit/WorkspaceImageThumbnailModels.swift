import CoreGraphics
import Foundation
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers

/// Downsampled thumbnail ready for a later presentation layer.
public struct WorkspaceImageThumbnail: Sendable, Equatable {
    public let pngData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let resolvedWorkspaceRelativePath: String
    public let contentModificationDate: Date
    public let sourceByteCount: Int64
    public let decodedByteCost: Int

    public init(
        pngData: Data,
        pixelWidth: Int,
        pixelHeight: Int,
        resolvedWorkspaceRelativePath: String,
        contentModificationDate: Date,
        sourceByteCount: Int64,
        decodedByteCost: Int
    ) {
        self.pngData = pngData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.resolvedWorkspaceRelativePath = resolvedWorkspaceRelativePath
        self.contentModificationDate = contentModificationDate
        self.sourceByteCount = sourceByteCount
        self.decodedByteCost = decodedByteCost
    }
}

public enum WorkspaceImageThumbnailFailure: Error, Equatable, Sendable {
    case missingFile
    case unreadableFile
    case decodeFailed
    case emptyImage
}

public enum WorkspaceImageThumbnailOutcome: Sendable, Equatable {
    case ready(WorkspaceImageThumbnail)
    case stayRaw(MarkdownImageStayRawReason)
    case failed(WorkspaceImageThumbnailFailure)
}

public struct WorkspaceImageThumbnailCacheStats: Sendable, Equatable {
    public var hits: Int
    public var misses: Int
    public var evictions: Int
    public var entryCount: Int
    public var totalByteCost: Int
    public var coalescedLoads: Int

    public init(
        hits: Int = 0,
        misses: Int = 0,
        evictions: Int = 0,
        entryCount: Int = 0,
        totalByteCost: Int = 0,
        coalescedLoads: Int = 0
    ) {
        self.hits = hits
        self.misses = misses
        self.evictions = evictions
        self.entryCount = entryCount
        self.totalByteCost = totalByteCost
        self.coalescedLoads = coalescedLoads
    }
}

public protocol WorkspaceImageThumbnailLoading: Sendable {
    func loadThumbnail(
        rootURL: URL,
        documentDirectoryRelativePath: String,
        source: String,
        maxPixelSize: Int
    ) async -> WorkspaceImageThumbnailOutcome
}

struct WorkspaceImageThumbnailDecodeResult: Equatable, Sendable {
    let pngData: Data
    let width: Int
    let height: Int
    let decodedByteCost: Int
}

enum WorkspaceImageThumbnailDecoder {
    static func decodePNGThumbnail(
        from imageData: Data,
        maxPixelSize: Int
    ) throws -> WorkspaceImageThumbnailDecodeResult {
        precondition(maxPixelSize > 0, "maxPixelSize must be positive")
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            throw WorkspaceImageThumbnailFailure.unreadableFile
        }
        guard CGImageSourceGetCount(source) > 0 else {
            throw WorkspaceImageThumbnailFailure.emptyImage
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw WorkspaceImageThumbnailFailure.decodeFailed
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else {
            throw WorkspaceImageThumbnailFailure.emptyImage
        }
        let pngData = try encodePNG(image)
        return WorkspaceImageThumbnailDecodeResult(
            pngData: pngData,
            width: width,
            height: height,
            decodedByteCost: width * height * 4
        )
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw WorkspaceImageThumbnailFailure.decodeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw WorkspaceImageThumbnailFailure.decodeFailed
        }
        return data as Data
    }
}

/// Bounded LRU cache keyed by byte-exact resolved root + path + nanosecond mtime + maxPixelSize.
struct WorkspaceImageThumbnailCache {
    struct Key: Hashable, Sendable {
        let resolvedRootPath: WorkspacePathByteKey
        let resolvedWorkspaceRelativePath: WorkspacePathByteKey
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        let maxPixelSize: Int

        init(
            resolvedRootPath: String,
            resolvedWorkspaceRelativePath: String,
            modificationSeconds: Int64,
            modificationNanoseconds: Int64,
            maxPixelSize: Int
        ) {
            self.resolvedRootPath = WorkspacePathByteKey(resolvedRootPath)
            self.resolvedWorkspaceRelativePath = WorkspacePathByteKey(resolvedWorkspaceRelativePath)
            self.modificationSeconds = modificationSeconds
            self.modificationNanoseconds = modificationNanoseconds
            self.maxPixelSize = maxPixelSize
        }
    }

    private struct Entry {
        let thumbnail: WorkspaceImageThumbnail
        let cost: Int
    }

    private let byteBudget: Int
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []
    private(set) var stats = WorkspaceImageThumbnailCacheStats()

    init(byteBudget: Int) {
        precondition(byteBudget > 0, "Thumbnail cache budget must be positive.")
        self.byteBudget = byteBudget
    }

    mutating func lookup(_ key: Key) -> WorkspaceImageThumbnail? {
        guard let entry = entries[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        stats.hits += 1
        return entry.thumbnail
    }

    mutating func recordMiss() {
        stats.misses += 1
    }

    mutating func recordCoalescedLoad() {
        stats.coalescedLoads += 1
    }

    mutating func insert(_ thumbnail: WorkspaceImageThumbnail, for key: Key) {
        let cost = max(thumbnail.decodedByteCost, 1)
        // Never wipe the entire cache for a single entry that exceeds the budget on its own.
        guard cost <= byteBudget else { return }
        if let existing = entries[key] {
            stats.totalByteCost -= existing.cost
            entries[key] = nil
            order.removeAll { $0 == key }
        }
        entries[key] = Entry(thumbnail: thumbnail, cost: cost)
        order.append(key)
        stats.totalByteCost += cost
        while stats.totalByteCost > byteBudget, let oldest = order.first {
            order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                stats.totalByteCost -= removed.cost
                stats.evictions += 1
            }
        }
        stats.entryCount = entries.count
        if stats.totalByteCost < 0 { stats.totalByteCost = 0 }
    }

    var snapshotStats: WorkspaceImageThumbnailCacheStats {
        var copy = stats
        copy.entryCount = entries.count
        return copy
    }
}
