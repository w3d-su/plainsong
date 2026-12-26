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
            return "\(url.lastPathComponent) is outside the open workspace."
        case let .assetFolderEscapesWorkspace(path):
            return "The asset folder path \(path) escapes the open workspace."
        case let .unsupportedImageType(name):
            return "\(name) is not a supported image type. Use PNG, JPEG, GIF, or WebP."
        case let .importedImageTooLarge(name, maxBytes):
            let limit = maxBytes % 1_048_576 == 0 ? "\(maxBytes / 1_048_576) MiB" : "\(maxBytes) byte"
            return "\(name) is larger than the \(limit) image import limit."
        case let .couldNotCreateAssetFile(name):
            return "Could not create \(name) in the asset folder."
        }
    }
}

public struct WorkspaceAnchoredImageProof: Sendable, Equatable {
    public let identity: WorkspaceFileSystemIdentity
    public let byteCount: Int64
    public let sha256Digest: String

    public init(identity: WorkspaceFileSystemIdentity, byteCount: Int64, sha256Digest: String) {
        self.identity = identity; self.byteCount = byteCount; self.sha256Digest = sha256Digest
    }
}

public struct WorkspacePublishedImageAsset: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let proof: WorkspaceAnchoredImageProof
    public let createdDirectoryRelativePaths: [String]

    public init(
        location: WorkspaceFileSystemLocation, proof: WorkspaceAnchoredImageProof,
        createdDirectoryRelativePaths: [String] = []
    ) {
        self.location = location; self.proof = proof; self.createdDirectoryRelativePaths = createdDirectoryRelativePaths
    }
}

public enum WorkspaceImageRollbackOutcome: Sendable, Equatable {
    case removed, alreadyMissing, retainedDifferentEntry
    case indeterminate(String)
}

/// Root-anchored atomic image publisher (`O_CREAT | O_EXCL` staging + `fsync` + `renameatx_np` + verified rollback).
public enum WorkspaceAnchoredImageWriter {
    public static func ensureDirectory(
        relativePath directoryRelativePath: String, under rootAuthority: WorkspaceFileSystemRootAuthority
    ) throws -> [String] {
        let trimmed = directoryRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else { try rootAuthority.validateCanonicalBinding(); return [] }
        let components = try WorkspaceRootContainment.normalizedRelativePath(trimmed)
            .splitOnPathSeparator(omittingEmptySubsequences: true).map(String.init)
        var created: [String] = []

        try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            try rootAuthority.validateCanonicalBinding()
            try rootAuthority.withRetainedRootDescriptor { rootFD in
                guard var currentFD = OwnedFD(taking: Darwin.fcntl(rootFD, F_DUPFD_CLOEXEC, 0)) else {
                    throw WorkspaceAnchoredFileSystemError.unreadable
                }
                var prefix = ""
                for component in components {
                    prefix = prefix.isEmpty ? component : "\(prefix)/\(component)"
                    if component.withCStringPreservingErrno({ Darwin.mkdirat(currentFD.rawValue, $0, 0o755) }) == 0 {
                        created.append(prefix)
                        try WorkspaceAnchoredFileSystem.syncDirectory(currentFD.rawValue)
                    } else if errno != EEXIST {
                        throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .unreadable)
                    }
                    guard let nextFD = OwnedFD(taking: DarwinFS.openat(
                        currentFD.rawValue, component, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                    )) else {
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

    public static func publish(
        data: Data, preferredFilename: String, inDirectory directoryRelativePath: String,
        under rootAuthority: WorkspaceFileSystemRootAuthority,
        allowUniqueSuffix: Bool = true, maximumBytes: Int64 = MarkdownImageAssetPolicy.maximumFileSizeBytes
    ) throws -> WorkspacePublishedImageAsset {
        guard Int64(data.count) <= maximumBytes else {
            throw WorkspaceImageAssetStoreError.importedImageTooLarge(preferredFilename, maximumBytes: maximumBytes)
        }
        let leaf = preferredFilename.splitOnPathSeparator(omittingEmptySubsequences: true).last.map(String.init) ?? ""
        let cleaned = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized = (!cleaned.isEmpty && cleaned != "." && cleaned != "..") ? cleaned : "image.png"
        let createdDirs = try ensureDirectory(relativePath: directoryRelativePath, under: rootAuthority)
        let digest = SHA256Hex.digest(of: data)

        do {
            return try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
                let normDir = (directoryRelativePath.isEmpty || directoryRelativePath == ".")
                    ? "" : try WorkspaceRootContainment.normalizedRelativePath(directoryRelativePath)
                let probeLoc = try rootAuthority
                    .location(relativePath: normDir.isEmpty ? sanitized : "\(normDir)/\(sanitized)")
                return try WorkspaceAnchoredFileSystem
                    .withAnchoredParent(at: probeLoc, hooks: .production) { chain, parentFD, _ in
                        let (chosenName, meta) = try stageAndRename(
                            data: data, preferredName: sanitized, allowUniqueSuffix: allowUniqueSuffix, chain: chain,
                            parentFD: parentFD
                        )
                        let finalLoc = try rootAuthority
                            .location(relativePath: normDir.isEmpty ? chosenName : "\(normDir)/\(chosenName)")
                        return WorkspacePublishedImageAsset(
                            location: finalLoc,
                            proof: .init(identity: meta.identity, byteCount: meta.byteCount, sha256Digest: digest),
                            createdDirectoryRelativePaths: createdDirs
                        )
                    }
            }
        } catch {
            removeEmptyDirectories(createdDirs, under: rootAuthority)
            throw error
        }
    }

    public static func rollback(_ asset: WorkspacePublishedImageAsset) -> WorkspaceImageRollbackOutcome {
        SecurityScopedAccess.withAccess(to: asset.location.securityScopedURL) {
            do {
                let outcome: WorkspaceImageRollbackOutcome = try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: asset.location, hooks: .production
                ) { chain, parentFD, leaf in
                    try chain.validateNamespace()
                    let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                    do { entry = try WorkspaceAnchoredFileSystem.entryIdentity(parentFD, leaf)
                    } catch WorkspaceAnchoredFileSystemError.missing {
                        return .alreadyMissing
                    }
                    guard entry.isRegularFile,
                          entry.identity == asset.proof.identity else { return .retainedDifferentEntry }
                    let readFD = try WorkspaceAnchoredFileSystem.openFile(
                        parentDescriptor: parentFD, leaf: leaf, flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
                    )
                    let meta = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: readFD.rawValue)
                    guard meta.identity == asset.proof.identity, meta.byteCount == asset.proof.byteCount,
                          try SHA256Hex.digest(descriptor: readFD.rawValue) == asset.proof.sha256Digest
                    else { return .retainedDifferentEntry }
                    try chain.validateNamespace()
                    guard DarwinFS.unlinkat(parentFD, leaf) == 0 else {
                        return errno == ENOENT ? .alreadyMissing : .indeterminate(String(cString: strerror(errno)))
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

    public static func readProof(
        at location: WorkspaceFileSystemLocation, maximumBytes: Int64 = MarkdownImageAssetPolicy.maximumFileSizeBytes
    ) throws -> WorkspaceAnchoredImageProof {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let result = try WorkspaceAnchoredFileSystem.fastReadOnly(
                rootAuthority: location.rootAuthority, relativePath: location.relativePath,
                maximumByteCount: Int(maximumBytes) + 1
            )
            guard Int64(result.data.count) <= maximumBytes else {
                throw WorkspaceImageAssetStoreError.importedImageTooLarge(
                    location.fileURL.lastPathComponent,
                    maximumBytes: maximumBytes
                )
            }
            return .init(
                identity: result.metadata.identity,
                byteCount: result.metadata.byteCount,
                sha256Digest: SHA256Hex.digest(of: result.data)
            )
        }
    }

    private static func stageAndRename(
        data: Data, preferredName: String, allowUniqueSuffix: Bool,
        chain: WorkspaceAnchoredDirectoryChain, parentFD: Int32
    ) throws -> (String, WorkspaceCoherentFileMetadata) {
        try chain.validateNamespace()
        let tempName = ".plainsong-img-\(UUID().uuidString.lowercased()).tmp"
        guard let tempFD = OwnedFD(taking: DarwinFS.openat(
            parentFD, tempName, flags: O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode: 0o644
        )) else { throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .unreadable) }
        var published = false
        defer { if !published { _ = DarwinFS.unlinkat(parentFD, tempName) } }
        try DarwinFS.writeAllBytes(data, descriptor: tempFD.rawValue)
        guard DarwinFS.syncDescriptor(tempFD.rawValue) == 0 else {
            throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .durabilityFailed)
        }
        let stagedMeta = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: tempFD.rawValue)
        guard stagedMeta.byteCount == Int64(data.count) else { throw WorkspaceAnchoredFileSystemError.unstable }
        try chain.validateNamespace()
        let chosenName = try publishExclusive(
            tempName: tempName, preferredName: preferredName, allowUniqueSuffix: allowUniqueSuffix, parentFD: parentFD
        )
        published = true
        try WorkspaceAnchoredFileSystem.syncDirectory(parentFD)
        try chain.validateNamespace()
        let finalEntry = try WorkspaceAnchoredFileSystem.entryIdentity(parentFD, chosenName)
        guard finalEntry.isRegularFile, finalEntry.identity == stagedMeta.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return (chosenName, stagedMeta)
    }

    private static func publishExclusive(
        tempName: String, preferredName: String, allowUniqueSuffix: Bool, parentFD: Int32
    ) throws -> String {
        let ns = preferredName as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? preferredName : ns.deletingPathExtension
        for attempt in 1 ... (allowUniqueSuffix ? 1000 : 1) {
            let candidate = attempt == 1 ? preferredName :
                (ext.isEmpty ? "\(stem)-\(attempt)" : "\(stem)-\(attempt).\(ext)")
            if DarwinFS
                .renameNoFollow(from: parentFD, tempName, to: parentFD, candidate, flags: UInt32(RENAME_EXCL)) == 0
            {
                return candidate
            }
            let code = errno
            if code == EEXIST, allowUniqueSuffix { continue }
            throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: .unreadable)
        }
        throw WorkspaceImageAssetStoreError.couldNotCreateAssetFile(preferredName)
    }

    private static func removeEmptyDirectories(
        _ relativePaths: [String],
        under rootAuthority: WorkspaceFileSystemRootAuthority
    ) {
        guard !relativePaths.isEmpty else { return }
        SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            rootAuthority.withRetainedRootDescriptor { rootFD in
                for path in relativePaths {
                    _ = DarwinFS.unlinkat(
                        rootFD,
                        path,
                        flags: AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY
                    )
                }
            }
        }
    }
}
