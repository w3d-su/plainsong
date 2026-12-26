import Foundation
import MarkdownCore

/// Bounded resource settings for one workspace-search request.
public struct WorkspaceSearchLimits: Sendable, Equatable {
    public static let defaultMaximumFileSizeBytes = 512 * 1024
    public static let defaultMaximumMatchesPerFile = 500
    public static let defaultMaximumMatchesPerQuery = 10000
    public static let defaultMaximumConcurrentReads = 4
    public static let defaultMaximumIgnoreFileSizeBytes = 64 * 1024
    public static let defaultMaximumIgnoreFiles = 128
    public static let defaultMaximumIgnoreFileProbes = 1024
    public static let defaultMaximumReportedSkippedFiles = 100
    public static let defaultMaximumProgressEvents = 100

    public let maximumFileSizeBytes: Int
    public let maximumMatchesPerFile: Int
    public let maximumMatchesPerQuery: Int
    public let maximumConcurrentReads: Int
    public let maximumIgnoreFileSizeBytes: Int
    public let maximumIgnoreFiles: Int
    public let maximumIgnoreFileProbes: Int
    public let maximumReportedSkippedFiles: Int
    public let maximumProgressEvents: Int

    public init(
        maximumFileSizeBytes: Int = WorkspaceSearchLimits.defaultMaximumFileSizeBytes,
        maximumMatchesPerFile: Int = WorkspaceSearchLimits.defaultMaximumMatchesPerFile,
        maximumMatchesPerQuery: Int = WorkspaceSearchLimits.defaultMaximumMatchesPerQuery,
        maximumConcurrentReads: Int = WorkspaceSearchLimits.defaultMaximumConcurrentReads,
        maximumIgnoreFileSizeBytes: Int = WorkspaceSearchLimits.defaultMaximumIgnoreFileSizeBytes,
        maximumIgnoreFiles: Int = WorkspaceSearchLimits.defaultMaximumIgnoreFiles,
        maximumIgnoreFileProbes: Int = WorkspaceSearchLimits.defaultMaximumIgnoreFileProbes,
        maximumReportedSkippedFiles: Int = WorkspaceSearchLimits.defaultMaximumReportedSkippedFiles,
        maximumProgressEvents: Int = WorkspaceSearchLimits.defaultMaximumProgressEvents
    ) {
        self.maximumFileSizeBytes = maximumFileSizeBytes
        self.maximumMatchesPerFile = maximumMatchesPerFile
        self.maximumMatchesPerQuery = maximumMatchesPerQuery
        self.maximumConcurrentReads = max(1, maximumConcurrentReads)
        self.maximumIgnoreFileSizeBytes = maximumIgnoreFileSizeBytes
        self.maximumIgnoreFiles = maximumIgnoreFiles
        self.maximumIgnoreFileProbes = maximumIgnoreFileProbes
        self.maximumReportedSkippedFiles = max(0, maximumReportedSkippedFiles)
        self.maximumProgressEvents = max(1, maximumProgressEvents)
    }
}

/// Stable identity for the exact UTF-8 text searched by `TextSearchEngine`.
public struct WorkspaceSearchContentFingerprint: Sendable, Equatable, Hashable {
    public let sha256Digest: String
    public let utf8ByteCount: Int

    public init(text: String) {
        var contiguous = text
        sha256Digest = contiguous.withUTF8 { SHA256Hex.digest(of: UnsafeRawBufferPointer($0)) }
        utf8ByteCount = contiguous.utf8.count
    }

    init(utf8Data: Data) {
        sha256Digest = SHA256Hex.digest(of: utf8Data)
        utf8ByteCount = utf8Data.count
    }
}

public enum WorkspaceSearchOverlayPathError: Sendable, Equatable {
    case emptyPath, absolutePath, pathTraversal
}

public enum WorkspaceSearchOverlayValidationError: Error, Sendable, Equatable {
    case invalidPath(path: String, reason: WorkspaceSearchOverlayPathError)
    case keyPathMismatch(key: String, overlayRelativePath: String)
    case normalizedCollision(relativePath: String)
}

/// Immutable unsaved text that takes precedence over on-disk workspace content.
public struct WorkspaceSearchOverlay: Sendable, Equatable {
    public let relativePath: String
    public let text: String

    public init(relativePath: String, text: String) throws {
        self.relativePath = try WorkspaceSearchOverlayCollection.normalizedPath(relativePath)
        self.text = text
    }
}

/// Validated, normalized dirty overlays for one search request.
public struct WorkspaceSearchOverlayCollection: Sendable, Equatable {
    public static let empty = WorkspaceSearchOverlayCollection(storage: [:])

    private let storage: [WorkspacePathByteKey: WorkspaceSearchOverlay]

    public init(_ overlays: [WorkspaceSearchOverlay]) throws {
        var storage: [WorkspacePathByteKey: WorkspaceSearchOverlay] = [:]
        for overlay in overlays.sorted(by: {
            WorkspacePathByteKey($0.relativePath) < WorkspacePathByteKey($1.relativePath)
        }) {
            let pathKey = WorkspacePathByteKey(overlay.relativePath)
            guard storage.updateValue(overlay, forKey: pathKey) == nil else {
                throw WorkspaceSearchOverlayValidationError.normalizedCollision(relativePath: overlay.relativePath)
            }
        }
        self.storage = storage
    }

    public init(validating overlays: [String: WorkspaceSearchOverlay]) throws {
        var storage: [WorkspacePathByteKey: WorkspaceSearchOverlay] = [:]
        for key in overlays.keys.sorted(by: { WorkspacePathByteKey($0) < WorkspacePathByteKey($1) }) {
            guard let overlay = overlays[key] else { continue }
            let normalizedKey = try Self.normalizedPath(key)
            let pathKey = WorkspacePathByteKey(normalizedKey)
            guard pathKey == WorkspacePathByteKey(overlay.relativePath) else {
                throw WorkspaceSearchOverlayValidationError.keyPathMismatch(
                    key: key,
                    overlayRelativePath: overlay.relativePath
                )
            }
            guard storage.updateValue(overlay, forKey: pathKey) == nil else {
                throw WorkspaceSearchOverlayValidationError.normalizedCollision(relativePath: normalizedKey)
            }
        }
        self.storage = storage
    }

    public var overlays: [WorkspaceSearchOverlay] {
        storage.sorted { $0.key < $1.key }.map(\.value)
    }

    subscript(relativePath: String) -> WorkspaceSearchOverlay? {
        storage[WorkspacePathByteKey(relativePath)]
    }

    fileprivate init(storage: [WorkspacePathByteKey: WorkspaceSearchOverlay]) {
        self.storage = storage
    }

    static func normalizedPath(_ path: String) throws -> String {
        do {
            return try WorkspaceRootContainment.normalizedRelativePath(path)
        } catch WorkspaceRootContainmentError.emptyRelativePath {
            throw WorkspaceSearchOverlayValidationError.invalidPath(path: path, reason: .emptyPath)
        } catch WorkspaceRootContainmentError.absolutePath {
            throw WorkspaceSearchOverlayValidationError.invalidPath(path: path, reason: .absolutePath)
        } catch {
            throw WorkspaceSearchOverlayValidationError.invalidPath(path: path, reason: .pathTraversal)
        }
    }
}

/// Immutable input for one workspace search.
public struct WorkspaceSearchRequest: Sendable, Equatable {
    public let rootAuthority: WorkspaceFileSystemRootAuthority
    public let rootIdentity: String
    public let snapshot: WorkspaceFileSnapshot
    public let workspaceGeneration: UInt64
    public let queryGeneration: UInt64
    public let query: TextSearchQuery
    public let dirtyOverlays: WorkspaceSearchOverlayCollection
    public let limits: WorkspaceSearchLimits

    public var rootURL: URL {
        rootAuthority.canonicalRootURL
    }

    public init(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        rootIdentity: String? = nil,
        snapshot: WorkspaceFileSnapshot,
        workspaceGeneration: UInt64,
        queryGeneration: UInt64,
        query: TextSearchQuery,
        dirtyOverlays: WorkspaceSearchOverlayCollection = .empty,
        limits: WorkspaceSearchLimits = .init()
    ) {
        self.rootAuthority = rootAuthority
        self.rootIdentity = rootIdentity ?? rootAuthority.canonicalRootURL.path(percentEncoded: false)
        self.snapshot = snapshot
        self.workspaceGeneration = workspaceGeneration
        self.queryGeneration = queryGeneration
        self.query = query
        self.dirtyOverlays = dirtyOverlays
        self.limits = limits
    }

    public init(
        rootURL: URL,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        rootIdentity: String? = nil,
        snapshot: WorkspaceFileSnapshot,
        workspaceGeneration: UInt64,
        queryGeneration: UInt64,
        query: TextSearchQuery,
        dirtyOverlays: WorkspaceSearchOverlayCollection = .empty,
        limits: WorkspaceSearchLimits = .init()
    ) throws {
        guard WorkspaceLiteralFileURL.pathBytesMatch(rootURL, rootAuthority.originalRootURL)
            || WorkspaceLiteralFileURL.pathBytesMatch(rootURL, rootAuthority.canonicalRootURL)
        else {
            throw WorkspaceSearchRequestError.rootAuthorityMismatch
        }
        self.init(
            rootAuthority: rootAuthority,
            rootIdentity: rootIdentity,
            snapshot: snapshot,
            workspaceGeneration: workspaceGeneration,
            queryGeneration: queryGeneration,
            query: query,
            dirtyOverlays: dirtyOverlays,
            limits: limits
        )
    }
}

public enum WorkspaceSearchRequestError: Error, Sendable, Equatable {
    case rootAuthorityMismatch
}

public struct WorkspaceSearchContext: Sendable, Equatable {
    public let rootIdentity: String
    public let workspaceGeneration: UInt64
    public let queryGeneration: UInt64

    public init(rootIdentity: String, workspaceGeneration: UInt64, queryGeneration: UInt64) {
        self.rootIdentity = rootIdentity
        self.workspaceGeneration = workspaceGeneration
        self.queryGeneration = queryGeneration
    }
}

public struct WorkspaceSearchFileAuthority: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let identity: WorkspaceFileSystemIdentity

    public init(location: WorkspaceFileSystemLocation, identity: WorkspaceFileSystemIdentity) {
        self.location = location
        self.identity = identity
    }
}

public struct WorkspaceSearchFileResult: Sendable, Equatable {
    public let relativePath: String
    public let contentFingerprint: WorkspaceSearchContentFingerprint
    public let matches: [TextSearchMatch]
    public let isTruncated: Bool
    public let fileAuthority: WorkspaceSearchFileAuthority?

    public init(
        relativePath: String,
        contentFingerprint: WorkspaceSearchContentFingerprint,
        matches: [TextSearchMatch],
        isTruncated: Bool,
        fileAuthority: WorkspaceSearchFileAuthority? = nil
    ) {
        self.relativePath = relativePath
        self.contentFingerprint = contentFingerprint
        self.matches = matches
        self.isTruncated = isTruncated
        self.fileAuthority = fileAuthority
    }
}

public enum WorkspaceSearchSkipReason: Sendable, Equatable {
    case disappeared, unreadable, invalidUTF8
    case oversized(byteCount: Int)
    case emptyPath, absolutePath, pathTraversal, symlinkEscape, unsupportedPhysicalFileKind
}

public struct WorkspaceSearchSkippedFile: Sendable, Equatable {
    public let relativePath: String
    public let reason: WorkspaceSearchSkipReason

    public init(relativePath: String, reason: WorkspaceSearchSkipReason) {
        self.relativePath = relativePath
        self.reason = reason
    }
}

public struct WorkspaceSearchProgress: Sendable, Equatable {
    public let completedFileCount: Int
    public let candidateFileCount: Int

    public init(completedFileCount: Int, candidateFileCount: Int) {
        self.completedFileCount = completedFileCount
        self.candidateFileCount = candidateFileCount
    }
}

public struct WorkspaceSearchReadInstrumentation: Sendable, Equatable {
    public let diskReadCount: Int
    public let diskReadByteCount: Int
    public let maximumConcurrentReads: Int
    public let maximumBufferedReadCount: Int
    public let maximumOutstandingReadCount: Int

    public init(
        diskReadCount: Int,
        diskReadByteCount: Int,
        maximumConcurrentReads: Int,
        maximumBufferedReadCount: Int,
        maximumOutstandingReadCount: Int
    ) {
        self.diskReadCount = diskReadCount
        self.diskReadByteCount = diskReadByteCount
        self.maximumConcurrentReads = maximumConcurrentReads
        self.maximumBufferedReadCount = maximumBufferedReadCount
        self.maximumOutstandingReadCount = maximumOutstandingReadCount
    }
}

public struct WorkspaceSearchSummary: Sendable, Equatable {
    public let candidateFileCount: Int
    public let searchedFileCount: Int
    public let skippedFileCount: Int
    public let ignoredFileCount: Int
    public let totalEmittedMatchCount: Int
    public let truncatedFilePaths: [String]
    public let isGloballyTruncated: Bool
    public let skippedFiles: [WorkspaceSearchSkippedFile]
    public let omittedSkippedFileCount: Int
    public let readInstrumentation: WorkspaceSearchReadInstrumentation

    public init(
        candidateFileCount: Int,
        searchedFileCount: Int,
        skippedFileCount: Int,
        ignoredFileCount: Int,
        totalEmittedMatchCount: Int,
        truncatedFilePaths: [String],
        isGloballyTruncated: Bool,
        skippedFiles: [WorkspaceSearchSkippedFile],
        omittedSkippedFileCount: Int,
        readInstrumentation: WorkspaceSearchReadInstrumentation
    ) {
        self.candidateFileCount = candidateFileCount
        self.searchedFileCount = searchedFileCount
        self.skippedFileCount = skippedFileCount
        self.ignoredFileCount = ignoredFileCount
        self.totalEmittedMatchCount = totalEmittedMatchCount
        self.truncatedFilePaths = truncatedFilePaths
        self.isGloballyTruncated = isGloballyTruncated
        self.skippedFiles = skippedFiles
        self.omittedSkippedFileCount = omittedSkippedFileCount
        self.readInstrumentation = readInstrumentation
    }

    public var hasPerFileTruncation: Bool {
        !truncatedFilePaths.isEmpty
    }

    public var isTruncated: Bool {
        hasPerFileTruncation || isGloballyTruncated
    }

    public var areSkippedFileDetailsTruncated: Bool {
        omittedSkippedFileCount > 0
    }
}

public enum WorkspaceSearchValidationError: Sendable, Equatable {
    case emptyQuery
    case newlineInQuery
    case overlongQuery(maximumUTF16Length: Int)
}

public enum WorkspaceSearchServiceFailure: Error, Sendable, Equatable {
    case unexpectedProducerFailure
}

public enum WorkspaceSearchEvent: Sendable, Equatable {
    case fileResult(WorkspaceSearchContext, WorkspaceSearchFileResult)
    case skippedFile(WorkspaceSearchContext, WorkspaceSearchSkippedFile)
    case progress(WorkspaceSearchContext, WorkspaceSearchProgress)
    case completed(WorkspaceSearchContext, WorkspaceSearchSummary)
    case failed(WorkspaceSearchContext, WorkspaceSearchServiceFailure)
    case validationFailure(WorkspaceSearchContext, WorkspaceSearchValidationError)
}
