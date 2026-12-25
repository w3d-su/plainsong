import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore

public enum WorkspaceImageAssetStoreError: LocalizedError, Equatable, Sendable {
    case currentFileOutsideWorkspace(URL)
    case assetFolderEscapesWorkspace(String)
    case unsupportedImageType(String)
    case importedImageTooLarge(String, maximumBytes: Int64)
    case couldNotCreateAssetFile(String)

    public var errorDescription: String? {
        switch self {
        case let .currentFileOutsideWorkspace(url):
            "\(url.lastPathComponent) is outside the open workspace."
        case let .assetFolderEscapesWorkspace(path):
            "The asset folder path \(path) escapes the open workspace."
        case let .unsupportedImageType(filename):
            "\(filename) is not a supported image type. Use PNG, JPEG, GIF, or WebP."
        case let .importedImageTooLarge(filename, maximumBytes):
            "\(filename) is larger than the \(Self.formattedByteLimit(maximumBytes)) image import limit."
        case let .couldNotCreateAssetFile(filename):
            "Could not create \(filename) in the asset folder."
        }
    }

    private static func formattedByteLimit(_ bytes: Int64) -> String {
        let mebibyte = 1024 * 1024
        guard bytes % Int64(mebibyte) == 0 else { return "\(bytes) byte" }
        return "\(bytes / Int64(mebibyte)) MiB"
    }
}

/// Verified physical proof of a published or referenced workspace image asset.
public struct WorkspaceAnchoredImageProof: Sendable, Equatable {
    public let identity: WorkspaceFileSystemIdentity
    public let byteCount: Int64
    public let sha256Digest: String

    public init(identity: WorkspaceFileSystemIdentity, byteCount: Int64, sha256Digest: String) {
        self.identity = identity
        self.byteCount = byteCount
        self.sha256Digest = sha256Digest
    }
}

/// A newly staged and exclusively published image asset that can be rolled back if the calling
/// edit transaction is abandoned, without retaining open ancestor file descriptors.
public struct WorkspacePublishedImageAsset: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let proof: WorkspaceAnchoredImageProof
    /// Non-empty relative paths of directories newly created while anchoring the destination folder,
    /// deepest first, so rollback can remove empty created directories.
    public let createdDirectoryRelativePaths: [String]

    public init(
        location: WorkspaceFileSystemLocation,
        proof: WorkspaceAnchoredImageProof,
        createdDirectoryRelativePaths: [String] = []
    ) {
        self.location = location
        self.proof = proof
        self.createdDirectoryRelativePaths = createdDirectoryRelativePaths
    }
}

/// Result of rolling back a `WorkspacePublishedImageAsset` after proving ownership.
public enum WorkspaceImageRollbackOutcome: Sendable, Equatable {
    case removed
    case alreadyMissing
    case retainedDifferentEntry
    case indeterminate(String)
}

/// Reusable root-anchored atomic image publisher (`O_CREAT | O_EXCL` staging + `fsync` +
/// `renameatx_np(RENAME_EXCL | RENAME_NOFOLLOW_ANY)` + verified rollback) with zero permanent
/// open ancestor file descriptors.
public enum WorkspaceAnchoredImageWriter {
    /// Creates any missing intermediate directories along `directoryRelativePath` beneath
    /// `rootAuthority` using `mkdirat` + `openat(O_DIRECTORY | O_NOFOLLOW)`, returning the
    /// relative paths of newly created directories (deepest first) for optional rollback.
    public static func ensureDirectory(
        relativePath directoryRelativePath: String,
        under rootAuthority: WorkspaceFileSystemRootAuthority
    ) throws -> [String] {
        let trimmed = directoryRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else {
            try rootAuthority.validateCanonicalBinding()
            return []
        }
        let normalized = try WorkspaceRootContainment.normalizedRelativePath(trimmed)
        let components = normalized.splitOnPathSeparator(omittingEmptySubsequences: true).map(String.init)
        var created: [String] = []

        try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            try rootAuthority.validateCanonicalBinding()
            try rootAuthority.withRetainedRootDescriptor { rootFD in
                var currentFD = try dupDirectory(rootFD)
                var prefix = ""
                for component in components {
                    prefix = prefix.isEmpty ? component : "\(prefix)/\(component)"
                    let made = component.withCStringPreservingErrno {
                        Darwin.mkdirat(currentFD.rawValue, $0, mode_t(0o755))
                    }
                    if made == 0 {
                        created.append(prefix)
                        try WorkspaceAnchoredFileSystem.syncDirectory(currentFD.rawValue)
                    } else if errno != EEXIST {
                        throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .unreadable)
                    }
                    let nextRaw = component.withCStringPreservingErrno {
                        Darwin.openat(currentFD.rawValue, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                    guard let nextFD = OwnedFD(taking: nextRaw) else {
                        let code = errno
                        throw (code == ELOOP || code == ENOTDIR)
                            ? WorkspaceAnchoredFileSystemError.symbolicLink
                            : WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: .unreadable)
                    }
                    currentFD = consume nextFD
                }
                try WorkspaceAnchoredFileSystem.syncDirectory(currentFD.rawValue)
            }
            try rootAuthority.validateCanonicalBinding()
        }
        return created.reversed()
    }

    /// Stages `data` in a hidden sibling temp file under `directoryRelativePath`, syncs it,
    /// publishes it exclusively under `preferredFilename` (or a suffixed variant `stem-2.ext`, …
    /// when `allowUniqueSuffix` is `true`), syncs the directory, and verifies the published inode.
    public static func publish(
        data: Data,
        preferredFilename: String,
        inDirectory directoryRelativePath: String,
        under rootAuthority: WorkspaceFileSystemRootAuthority,
        allowUniqueSuffix: Bool = true,
        maximumBytes: Int64 = MarkdownImageAssetPolicy.maximumFileSizeBytes
    ) throws -> WorkspacePublishedImageAsset {
        guard Int64(data.count) <= maximumBytes else {
            throw WorkspaceImageAssetStoreError.importedImageTooLarge(preferredFilename, maximumBytes: maximumBytes)
        }
        let sanitized = sanitizeFilename(preferredFilename)
        let createdDirs = try ensureDirectory(relativePath: directoryRelativePath, under: rootAuthority)
        let digest = SHA256Hex.digest(of: data)

        do {
            return try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
                let normalizedDir = directoryRelativePath.isEmpty || directoryRelativePath == "."
                    ? ""
                    : try WorkspaceRootContainment.normalizedRelativePath(directoryRelativePath)
                let probeLocation = try rootAuthority.location(
                    relativePath: normalizedDir.isEmpty ? sanitized : "\(normalizedDir)/\(sanitized)"
                )
                return try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: probeLocation, hooks: .production
                ) { chain, parentFD, _ in
                    try stageAndPublish(
                        StagePublishRequest(
                            data: data,
                            digest: digest,
                            sanitizedName: sanitized,
                            normalizedDir: normalizedDir,
                            allowUniqueSuffix: allowUniqueSuffix,
                            createdDirs: createdDirs,
                            rootAuthority: rootAuthority
                        ),
                        chain: chain,
                        parentFD: parentFD
                    )
                }
            }
        } catch {
            removeEmptyDirectories(createdDirs, under: rootAuthority)
            throw error
        }
    }

    /// Removes a previously published asset only if the entry at `asset.location` still proves
    /// exact inode identity and byte/SHA-256 content match, then prunes any empty directories
    /// created by `publish`.
    public static func rollback(_ asset: WorkspacePublishedImageAsset) -> WorkspaceImageRollbackOutcome {
        SecurityScopedAccess.withAccess(to: asset.location.securityScopedURL) {
            do {
                let outcome: WorkspaceImageRollbackOutcome = try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: asset.location, hooks: .production
                ) { chain, parentFD, leaf in
                    try chain.validateNamespace()
                    let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                    do {
                        entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parentFD, component: leaf
                        )
                    } catch WorkspaceAnchoredFileSystemError.missing {
                        return .alreadyMissing
                    }
                    guard entry.isRegularFile, entry.identity == asset.proof.identity else {
                        return .retainedDifferentEntry
                    }
                    let readFD = try WorkspaceAnchoredFileSystem.openFile(
                        parentDescriptor: parentFD, leaf: leaf,
                        flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
                    )
                    let meta = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: readFD.rawValue)
                    guard meta.identity == asset.proof.identity, meta.byteCount == asset.proof.byteCount else {
                        return .retainedDifferentEntry
                    }
                    let actualDigest = try WorkspaceAnchoredFileSystem.sha256Digest(descriptor: readFD.rawValue)
                    guard actualDigest == asset.proof.sha256Digest else {
                        return .retainedDifferentEntry
                    }
                    try chain.validateNamespace()
                    let unlinked = leaf.withCStringPreservingErrno { Darwin.unlinkat(parentFD, $0, 0) }
                    guard unlinked == 0 else {
                        return errno == ENOENT
                            ? .alreadyMissing
                            : .indeterminate(String(cString: strerror(errno)))
                    }
                    try WorkspaceAnchoredFileSystem.syncDirectory(parentFD)
                    return .removed
                }
                if outcome == .removed || outcome == .alreadyMissing {
                    removeEmptyDirectories(asset.createdDirectoryRelativePaths, under: asset.location.rootAuthority)
                }
                return outcome
            } catch WorkspaceAnchoredFileSystemError.missing {
                return .alreadyMissing
            } catch {
                return .indeterminate(error.localizedDescription)
            }
        }
    }

    /// Reads and proves an existing in-workspace image file without opening permanent FDs.
    public static func readProof(
        at location: WorkspaceFileSystemLocation,
        maximumBytes: Int64 = MarkdownImageAssetPolicy.maximumFileSizeBytes
    ) throws -> WorkspaceAnchoredImageProof {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let result = try WorkspaceAnchoredFileSystem.fastReadOnly(
                rootAuthority: location.rootAuthority,
                relativePath: location.relativePath,
                maximumByteCount: Int(maximumBytes) + 1
            )
            guard Int64(result.data.count) <= maximumBytes else {
                throw WorkspaceImageAssetStoreError.importedImageTooLarge(
                    location.fileURL.lastPathComponent, maximumBytes: maximumBytes
                )
            }
            return WorkspaceAnchoredImageProof(
                identity: result.metadata.identity,
                byteCount: result.metadata.byteCount,
                sha256Digest: SHA256Hex.digest(of: result.data)
            )
        }
    }
}

private extension WorkspaceAnchoredImageWriter {
    struct StagePublishRequest {
        let data: Data
        let digest: String
        let sanitizedName: String
        let normalizedDir: String
        let allowUniqueSuffix: Bool
        let createdDirs: [String]
        let rootAuthority: WorkspaceFileSystemRootAuthority
    }

    static func stageAndPublish(
        _ request: StagePublishRequest,
        chain: WorkspaceAnchoredDirectoryChain,
        parentFD: Int32
    ) throws -> WorkspacePublishedImageAsset {
        try chain.validateNamespace()
        let tempName = ".plainsong-img-\(UUID().uuidString.lowercased()).tmp"
        let tempRaw = tempName.withCStringPreservingErrno {
            Darwin.openat(parentFD, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
        }
        guard let tempFD = OwnedFD(taking: tempRaw) else {
            throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .unreadable)
        }
        var published = false
        defer {
            if !published {
                _ = tempName.withCStringPreservingErrno { Darwin.unlinkat(parentFD, $0, 0) }
            }
        }

        try DarwinFS.writeAllBytes(request.data, descriptor: tempFD.rawValue)
        guard DarwinFS.syncDescriptor(tempFD.rawValue) == 0 else {
            throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .durabilityFailed)
        }
        let stagedMeta = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: tempFD.rawValue)
        guard stagedMeta.byteCount == Int64(request.data.count) else {
            throw WorkspaceAnchoredFileSystemError.unstable
        }

        try chain.validateNamespace()
        let chosenName = try publishExclusive(
            tempName: tempName,
            preferredName: request.sanitizedName,
            allowUniqueSuffix: request.allowUniqueSuffix,
            parentFD: parentFD
        )
        published = true
        try WorkspaceAnchoredFileSystem.syncDirectory(parentFD)
        try chain.validateNamespace()

        let finalEntry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
            parentDescriptor: parentFD, component: chosenName
        )
        guard finalEntry.isRegularFile, finalEntry.identity == stagedMeta.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        let finalRel = request.normalizedDir.isEmpty ? chosenName : "\(request.normalizedDir)/\(chosenName)"
        let finalLoc = try request.rootAuthority.location(relativePath: finalRel)
        return WorkspacePublishedImageAsset(
            location: finalLoc,
            proof: WorkspaceAnchoredImageProof(
                identity: stagedMeta.identity,
                byteCount: stagedMeta.byteCount,
                sha256Digest: request.digest
            ),
            createdDirectoryRelativePaths: request.createdDirs
        )
    }

    static func publishExclusive(
        tempName: String,
        preferredName: String,
        allowUniqueSuffix: Bool,
        parentFD: Int32
    ) throws -> String {
        let maxAttempts = allowUniqueSuffix ? 1000 : 1
        let nsName = preferredName as NSString
        let ext = nsName.pathExtension
        let stem = ext.isEmpty ? preferredName : nsName.deletingPathExtension

        for attempt in 1 ... maxAttempts {
            let candidate = if attempt == 1 {
                preferredName
            } else if ext.isEmpty {
                "\(stem)-\(attempt)"
            } else {
                "\(stem)-\(attempt).\(ext)"
            }
            let result = tempName.withCStringPreservingErrno { src in
                candidate.withCStringPreservingErrno { dst in
                    Darwin.renameatx_np(parentFD, src, parentFD, dst, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY))
                }
            }
            if result == 0 { return candidate }
            let code = errno
            if code == EEXIST, allowUniqueSuffix { continue }
            throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: .unreadable)
        }
        throw WorkspaceImageAssetStoreError.couldNotCreateAssetFile(preferredName)
    }

    static func removeEmptyDirectories(
        _ relativePaths: [String],
        under rootAuthority: WorkspaceFileSystemRootAuthority
    ) {
        guard !relativePaths.isEmpty else { return }
        SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            rootAuthority.withRetainedRootDescriptor { rootFD in
                for path in relativePaths {
                    _ = path.withCStringPreservingErrno {
                        Darwin.unlinkat(rootFD, $0, AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY)
                    }
                }
            }
        }
    }

    static func dupDirectory(_ fd: Int32) throws -> OwnedFD {
        let duplicated = Darwin.fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard let owned = OwnedFD(taking: duplicated) else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        return owned
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let leaf = raw.splitOnPathSeparator(omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let cleaned = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "image.png" }
        return cleaned
    }
}
