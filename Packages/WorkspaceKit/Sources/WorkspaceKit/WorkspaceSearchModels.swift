import Foundation
import MarkdownCore

/// Bounded resource settings for one workspace-search request.
public struct WorkspaceSearchLimits: Sendable, Equatable {
    public static let defaultMaximumFileSizeBytes = 512 * 1024, defaultMaximumMatchesPerFile = 500,
                      defaultMaximumMatchesPerQuery = 10000, defaultMaximumConcurrentReads = 4,
                      defaultMaximumIgnoreFileSizeBytes = 64 * 1024, defaultMaximumIgnoreFiles = 128,
                      defaultMaximumIgnoreFileProbes = 1024, defaultMaximumReportedSkippedFiles = 100,
                      defaultMaximumProgressEvents = 100

    public let maximumFileSizeBytes, maximumMatchesPerFile, maximumMatchesPerQuery, maximumConcurrentReads: Int
    public let maximumIgnoreFileSizeBytes, maximumIgnoreFiles, maximumIgnoreFileProbes: Int
    public let maximumReportedSkippedFiles, maximumProgressEvents: Int

    public init(
        maximumFileSizeBytes: Int = defaultMaximumFileSizeBytes,
        maximumMatchesPerFile: Int = defaultMaximumMatchesPerFile,
        maximumMatchesPerQuery: Int = defaultMaximumMatchesPerQuery,
        maximumConcurrentReads: Int = defaultMaximumConcurrentReads,
        maximumIgnoreFileSizeBytes: Int = defaultMaximumIgnoreFileSizeBytes,
        maximumIgnoreFiles: Int = defaultMaximumIgnoreFiles,
        maximumIgnoreFileProbes: Int = defaultMaximumIgnoreFileProbes,
        maximumReportedSkippedFiles: Int = defaultMaximumReportedSkippedFiles,
        maximumProgressEvents: Int = defaultMaximumProgressEvents
    ) {
        (self.maximumFileSizeBytes, self.maximumMatchesPerFile) = (maximumFileSizeBytes, maximumMatchesPerFile)
        (self.maximumMatchesPerQuery, self.maximumConcurrentReads) = (
            maximumMatchesPerQuery,
            max(1, maximumConcurrentReads)
        )
        (self.maximumIgnoreFileSizeBytes, self.maximumIgnoreFiles) = (maximumIgnoreFileSizeBytes, maximumIgnoreFiles)
        (self.maximumIgnoreFileProbes, self.maximumReportedSkippedFiles) = (
            maximumIgnoreFileProbes,
            max(0, maximumReportedSkippedFiles)
        )
        self.maximumProgressEvents = max(1, maximumProgressEvents)
    }
}

/// Stable identity for the exact UTF-8 text searched by `TextSearchEngine`.
///
/// The digest is the lowercase hexadecimal SHA-256 of the text's UTF-8 bytes. The byte
/// count is carried separately so callers can compare both values without relying on
/// process-randomized Swift hashing or filesystem metadata.
public struct WorkspaceSearchContentFingerprint: Sendable, Equatable, Hashable {
    public let sha256Digest: String
    public let utf8ByteCount: Int

    /// Pure fingerprinting entry point for disk text, dirty overlays, and activated sessions.
    public init(text: String) {
        var contiguous = text
        sha256Digest = contiguous.withUTF8 { SHA256Hex.digest(of: UnsafeRawBufferPointer($0)) }
        utf8ByteCount = contiguous.utf8.count
    }
}

public enum WorkspaceSearchOverlayPathError: Sendable, Equatable { case emptyPath, absolutePath, pathTraversal }

public enum WorkspaceSearchOverlayValidationError: Error, Sendable, Equatable {
    case invalidPath(path: String, reason: WorkspaceSearchOverlayPathError)
    case keyPathMismatch(key: String, overlayRelativePath: String), normalizedCollision(relativePath: String)
}

/// Immutable unsaved text that takes precedence over on-disk workspace content.
public struct WorkspaceSearchOverlay: Sendable, Equatable {
    public let relativePath, text: String

    public init(relativePath: String, text: String) throws {
        (self.relativePath, self.text) = try (WorkspaceSearchOverlayCollection.normalizedPath(relativePath), text)
    }
}

/// Validated, normalized dirty overlays for one search request.
///
/// Invalid paths, key/path mismatches, and multiple inputs that normalize to the same path
/// bytes are rejected. Canonically equivalent Unicode spellings remain distinct filesystem
/// paths. No winner is selected according to dictionary iteration order.
public struct WorkspaceSearchOverlayCollection: Sendable, Equatable {
    public static let empty = WorkspaceSearchOverlayCollection(storage: [:])
    private let storage: [WorkspacePathByteKey: WorkspaceSearchOverlay]

    public init(_ overlays: [WorkspaceSearchOverlay]) throws {
        try self.init(entries: overlays.map { ($0.relativePath, $0) }, validateKeys: false)
    }

    /// Validates legacy/keyed inputs without trusting either the dictionary key or value path.
    public init(validating overlays: [String: WorkspaceSearchOverlay]) throws {
        try self.init(entries: Array(overlays), validateKeys: true)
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

    private init(entries: [(String, WorkspaceSearchOverlay)], validateKeys: Bool) throws {
        var map: [WorkspacePathByteKey: WorkspaceSearchOverlay] = [:]
        for (rawKey, overlay) in entries.sorted(by: { WorkspacePathByteKey($0.0) < WorkspacePathByteKey($1.0) }) {
            let path = validateKeys ? try Self.normalizedPath(rawKey) : overlay.relativePath
            let key = WorkspacePathByteKey(path)
            if validateKeys, key != WorkspacePathByteKey(overlay.relativePath) {
                throw WorkspaceSearchOverlayValidationError.keyPathMismatch(
                    key: rawKey,
                    overlayRelativePath: overlay.relativePath
                )
            }
            guard map.updateValue(overlay, forKey: key) == nil else {
                throw WorkspaceSearchOverlayValidationError.normalizedCollision(relativePath: path)
            }
        }
        storage = map
    }

    static func normalizedPath(_ path: String) throws -> String {
        do {
            return try WorkspaceRootContainment.normalizedRelativePath(path)
        } catch {
            let reason: WorkspaceSearchOverlayPathError = switch error {
            case WorkspaceRootContainmentError.emptyRelativePath: .emptyPath
            case WorkspaceRootContainmentError.absolutePath: .absolutePath
            default: .pathTraversal
            }
            throw WorkspaceSearchOverlayValidationError.invalidPath(path: path, reason: reason)
        }
    }
}

/// Immutable input for one workspace search.
public struct WorkspaceSearchRequest: Sendable, Equatable {
    public let rootAuthority: WorkspaceFileSystemRootAuthority
    public let rootIdentity: String
    public let snapshot: WorkspaceFileSnapshot
    public let workspaceGeneration, queryGeneration: UInt64
    public let query: TextSearchQuery
    public let dirtyOverlays: WorkspaceSearchOverlayCollection
    public let limits: WorkspaceSearchLimits

    /// Derived canonical root spelling from `rootAuthority`. This is not an independent
    /// namespace selector; filesystem work always uses the retained authority.
    public var rootURL: URL {
        rootAuthority.canonicalRootURL
    }

    public init(
        rootAuthority: WorkspaceFileSystemRootAuthority, rootIdentity: String? = nil,
        snapshot: WorkspaceFileSnapshot, workspaceGeneration: UInt64, queryGeneration: UInt64,
        query: TextSearchQuery, dirtyOverlays: WorkspaceSearchOverlayCollection = .empty,
        limits: WorkspaceSearchLimits = .init()
    ) {
        self.rootAuthority = rootAuthority
        self.rootIdentity = rootIdentity ?? rootAuthority.canonicalRootURL.path(percentEncoded: false)
        (self.snapshot, self.workspaceGeneration, self.queryGeneration) = (
            snapshot,
            workspaceGeneration,
            queryGeneration
        )
        (self.query, self.dirtyOverlays, self.limits) = (query, dirtyOverlays, limits)
    }

    public init(
        rootURL: URL, rootAuthority: WorkspaceFileSystemRootAuthority, rootIdentity: String? = nil,
        snapshot: WorkspaceFileSnapshot, workspaceGeneration: UInt64, queryGeneration: UInt64,
        query: TextSearchQuery, dirtyOverlays: WorkspaceSearchOverlayCollection = .empty,
        limits: WorkspaceSearchLimits = .init()
    ) throws {
        guard WorkspaceLiteralFileURL.pathBytesMatch(rootURL, rootAuthority.originalRootURL)
            || WorkspaceLiteralFileURL.pathBytesMatch(rootURL, rootAuthority.canonicalRootURL)
        else { throw WorkspaceSearchRequestError.rootAuthorityMismatch }
        self.init(
            rootAuthority: rootAuthority, rootIdentity: rootIdentity, snapshot: snapshot,
            workspaceGeneration: workspaceGeneration, queryGeneration: queryGeneration,
            query: query, dirtyOverlays: dirtyOverlays, limits: limits
        )
    }
}

public enum WorkspaceSearchRequestError: Error, Sendable, Equatable { case rootAuthorityMismatch }

/// Stable identity attached to every event from a search request.
public struct WorkspaceSearchContext: Sendable, Equatable {
    public let rootIdentity: String
    public let workspaceGeneration, queryGeneration: UInt64

    public init(rootIdentity: String, workspaceGeneration: UInt64, queryGeneration: UInt64) {
        (self.rootIdentity, self.workspaceGeneration, self.queryGeneration) = (
            rootIdentity,
            workspaceGeneration,
            queryGeneration
        )
    }
}

/// Exact physical file searched beneath an immutable root authority.
///
/// Activation must use `location` together with `identity` rather than deriving a new
/// path authority from `relativePath`. The identity is sampled from the same descriptor
/// used for the production bounded read or overlay eligibility validation.
public struct WorkspaceSearchFileAuthority: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let identity: WorkspaceFileSystemIdentity

    public init(location: WorkspaceFileSystemLocation, identity: WorkspaceFileSystemIdentity) {
        (self.location, self.identity) = (location, identity)
    }
}

public struct WorkspaceSearchFileResult: Sendable, Equatable {
    public let relativePath: String
    public let contentFingerprint: WorkspaceSearchContentFingerprint
    public let matches: [TextSearchMatch]
    public let isTruncated: Bool
    public let fileAuthority: WorkspaceSearchFileAuthority?

    public init(
        relativePath: String, contentFingerprint: WorkspaceSearchContentFingerprint,
        matches: [TextSearchMatch], isTruncated: Bool, fileAuthority: WorkspaceSearchFileAuthority? = nil
    ) {
        (self.relativePath, self.contentFingerprint, self.matches) = (relativePath, contentFingerprint, matches)
        (self.isTruncated, self.fileAuthority) = (isTruncated, fileAuthority)
    }
}

public enum WorkspaceSearchSkipReason: Sendable, Equatable {
    case disappeared, unreadable, invalidUTF8, oversized(byteCount: Int)
    case emptyPath, absolutePath, pathTraversal, symlinkEscape, unsupportedPhysicalFileKind
}

/// A nonfatal file-level failure. Search continues after every skipped file.
public struct WorkspaceSearchSkippedFile: Sendable, Equatable {
    public let relativePath: String
    public let reason: WorkspaceSearchSkipReason

    public init(relativePath: String, reason: WorkspaceSearchSkipReason) {
        (self.relativePath, self.reason) = (relativePath, reason)
    }
}

public struct WorkspaceSearchProgress: Sendable, Equatable {
    public let completedFileCount, candidateFileCount: Int

    public init(completedFileCount: Int, candidateFileCount: Int) {
        (self.completedFileCount, self.candidateFileCount) = (completedFileCount, candidateFileCount)
    }
}

/// Resource observations from a completed request, useful for deterministic tests and tuning.
public struct WorkspaceSearchReadInstrumentation: Sendable, Equatable {
    public let diskReadCount, diskReadByteCount, maximumConcurrentReads: Int
    public let maximumBufferedReadCount, maximumOutstandingReadCount: Int

    public init(
        diskReadCount: Int, diskReadByteCount: Int, maximumConcurrentReads: Int,
        maximumBufferedReadCount: Int, maximumOutstandingReadCount: Int
    ) {
        (self.diskReadCount, self.diskReadByteCount) = (diskReadCount, diskReadByteCount)
        (self.maximumConcurrentReads, self.maximumBufferedReadCount) = (
            maximumConcurrentReads,
            maximumBufferedReadCount
        )
        self.maximumOutstandingReadCount = maximumOutstandingReadCount
    }
}

public struct WorkspaceSearchSummary: Sendable, Equatable {
    public let candidateFileCount, searchedFileCount, skippedFileCount, ignoredFileCount, totalEmittedMatchCount: Int
    public let truncatedFilePaths: [String]
    public let isGloballyTruncated: Bool
    public let skippedFiles: [WorkspaceSearchSkippedFile]
    public let omittedSkippedFileCount: Int
    public let readInstrumentation: WorkspaceSearchReadInstrumentation

    public init(
        candidateFileCount: Int, searchedFileCount: Int, skippedFileCount: Int, ignoredFileCount: Int,
        totalEmittedMatchCount: Int, truncatedFilePaths: [String], isGloballyTruncated: Bool,
        skippedFiles: [WorkspaceSearchSkippedFile], omittedSkippedFileCount: Int,
        readInstrumentation: WorkspaceSearchReadInstrumentation
    ) {
        (self.candidateFileCount, self.searchedFileCount) = (candidateFileCount, searchedFileCount)
        (self.skippedFileCount, self.ignoredFileCount) = (skippedFileCount, ignoredFileCount)
        (self.totalEmittedMatchCount, self.truncatedFilePaths) = (totalEmittedMatchCount, truncatedFilePaths)
        (self.isGloballyTruncated, self.skippedFiles) = (isGloballyTruncated, skippedFiles)
        (self.omittedSkippedFileCount, self.readInstrumentation) = (omittedSkippedFileCount, readInstrumentation)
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
    case emptyQuery, newlineInQuery, overlongQuery(maximumUTF16Length: Int)
}

/// Typed terminal failure for an unexpected producer-level fault.
public enum WorkspaceSearchServiceFailure: Error, Sendable, Equatable { case unexpectedProducerFailure }

/// Ordered events from a cancellable workspace-search request.
public enum WorkspaceSearchEvent: Sendable, Equatable {
    case fileResult(WorkspaceSearchContext, WorkspaceSearchFileResult)
    case skippedFile(WorkspaceSearchContext, WorkspaceSearchSkippedFile)
    case progress(WorkspaceSearchContext, WorkspaceSearchProgress)
    case completed(WorkspaceSearchContext, WorkspaceSearchSummary)
    case failed(WorkspaceSearchContext, WorkspaceSearchServiceFailure)
    case validationFailure(WorkspaceSearchContext, WorkspaceSearchValidationError)
}
