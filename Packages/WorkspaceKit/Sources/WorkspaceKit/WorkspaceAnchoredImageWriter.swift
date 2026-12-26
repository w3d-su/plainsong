import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore

private typealias Anchored = WorkspaceAnchoredFileSystem
private typealias AnchoredError = WorkspaceAnchoredFileSystemError
private typealias Authority = WorkspaceFileSystemRootAuthority
private typealias Location = WorkspaceFileSystemLocation

public enum WorkspaceImageAssetStoreError: LocalizedError, Equatable, Sendable {
    case currentFileOutsideWorkspace(URL)
    case assetFolderEscapesWorkspace(String), unsupportedImageType(String), couldNotCreateAssetFile(String)
    case importedImageTooLarge(String, maximumBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case let .currentFileOutsideWorkspace(url): return "\(url.lastPathComponent) is outside the open workspace."
        case let .assetFolderEscapesWorkspace(path): return "The asset folder path \(path) escapes the open workspace."
        case let .unsupportedImageType(name):
            return "\(name) is not a supported image type. Use PNG, JPEG, GIF, or WebP."
        case let .importedImageTooLarge(name, maxBytes):
            let limit = maxBytes % 1_048_576 == 0 ? "\(maxBytes / 1_048_576) MiB" : "\(maxBytes) byte"
            return "\(name) is larger than the \(limit) image import limit."
        case let .couldNotCreateAssetFile(name): return "Could not create \(name) in the asset folder."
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
        location: WorkspaceFileSystemLocation,
        proof: WorkspaceAnchoredImageProof,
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
    public static func ensureDirectory(relativePath dirPath: String,
                                       under rootAuthority: WorkspaceFileSystemRootAuthority) throws -> [String]
    {
        let trimmed = dirPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else { try rootAuthority.validateCanonicalBinding(); return [] }
        let comps = try WorkspaceRootContainment.normalizedRelativePath(trimmed)
            .splitOnPathSeparator(omittingEmptySubsequences: true).map(String.init)
        var created: [String] = []
        try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            try rootAuthority.validateCanonicalBinding()
            try rootAuthority.withRetainedRootDescriptor { rootFD in
                guard var curFD = OwnedFD(taking: Darwin.fcntl(rootFD, F_DUPFD_CLOEXEC, 0))
                else { throw AnchoredError.unreadable }
                var prefix = ""
                for comp in comps {
                    prefix = prefix.isEmpty ? comp : "\(prefix)/\(comp)"
                    if comp.withCStringPreservingErrno({ Darwin.mkdirat(curFD.rawValue, $0, 0o755) }) == 0 {
                        created.append(prefix); try Anchored.syncDirectory(curFD.rawValue)
                    } else if errno != EEXIST {
                        throw Anchored.writeFailure(errorNumber: errno, otherwise: .unreadable)
                    }
                    guard let nextFD = OwnedFD(taking: DarwinFS.openat(
                        curFD.rawValue, comp, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                    )) else {
                        let code = errno
                        throw (code == ELOOP || code == ENOTDIR) ? AnchoredError.symbolicLink : Anchored.writeFailure(
                            errorNumber: code,
                            otherwise: .unreadable
                        )
                    }
                    curFD = consume nextFD
                }
                try Anchored.syncDirectory(curFD.rawValue)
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
        let leaf = (preferredFilename.splitOnPathSeparator(omittingEmptySubsequences: true).last.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized = (!leaf.isEmpty && leaf != "." && leaf != "..") ? leaf : "image.png"
        let createdDirs = try ensureDirectory(relativePath: directoryRelativePath, under: rootAuthority)
        let digest = SHA256Hex.digest(of: data)
        do {
            return try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
                let normDir = (directoryRelativePath.isEmpty || directoryRelativePath == ".")
                    ? "" : try WorkspaceRootContainment.normalizedRelativePath(directoryRelativePath)
                let probe = try rootAuthority
                    .location(relativePath: normDir.isEmpty ? sanitized : "\(normDir)/\(sanitized)")
                return try Anchored.withAnchoredParent(at: probe, hooks: .production) { chain, parentFD, _ in
                    let (chosen, meta) = try stageAndRename(data, sanitized, allowUniqueSuffix, chain, parentFD)
                    let finalLoc = try rootAuthority
                        .location(relativePath: normDir.isEmpty ? chosen : "\(normDir)/\(chosen)")
                    return .init(
                        location: finalLoc, proof: .init(
                            identity: meta.identity,
                            byteCount: meta.byteCount,
                            sha256Digest: digest
                        ),
                        createdDirectoryRelativePaths: createdDirs
                    )
                }
            }
        } catch { removeEmptyDirs(createdDirs, under: rootAuthority); throw error }
    }

    public static func rollback(_ asset: WorkspacePublishedImageAsset) -> WorkspaceImageRollbackOutcome {
        do {
            let outcome: WorkspaceImageRollbackOutcome = try Anchored
                .withScopedParent(at: asset.location) { chain, parentFD, leaf in
                    try chain.validateNamespace()
                    let entry: Anchored.DirectoryEntryIdentity
                    do { entry = try Anchored.entryIdentity(parentFD, leaf) } catch AnchoredError
                        .missing { return .alreadyMissing }
                    guard entry.isRegularFile,
                          entry.identity == asset.proof.identity else { return .retainedDifferentEntry }
                    let readFD = try Anchored.openFile(
                        parentDescriptor: parentFD,
                        leaf: leaf,
                        flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
                    )
                    let meta = try Anchored.regularFileMetadata(descriptor: readFD.rawValue)
                    guard meta.identity == asset.proof.identity, meta.byteCount == asset.proof.byteCount,
                          try SHA256Hex.digest(descriptor: readFD.rawValue) == asset.proof.sha256Digest
                    else { return .retainedDifferentEntry }
                    try chain.validateNamespace()
                    guard DarwinFS.unlinkat(parentFD, leaf) == 0 else {
                        return errno == ENOENT ? .alreadyMissing : .indeterminate(String(cString: strerror(errno)))
                    }
                    try Anchored.syncDirectory(parentFD)
                    return .removed
                }
            if outcome == .removed || outcome == .alreadyMissing {
                removeEmptyDirs(asset.createdDirectoryRelativePaths, under: asset.location.rootAuthority)
            }
            return outcome
        } catch AnchoredError.missing {
            return .alreadyMissing
        } catch {
            return .indeterminate(error.localizedDescription)
        }
    }

    public static func readProof(
        at location: WorkspaceFileSystemLocation, maximumBytes: Int64 = MarkdownImageAssetPolicy.maximumFileSizeBytes
    ) throws -> WorkspaceAnchoredImageProof {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let res = try Anchored.fastReadOnly(
                rootAuthority: location.rootAuthority, relativePath: location.relativePath,
                maximumByteCount: Int(maximumBytes) + 1
            )
            guard Int64(res.data.count) <= maximumBytes else {
                throw WorkspaceImageAssetStoreError.importedImageTooLarge(
                    location.fileURL.lastPathComponent,
                    maximumBytes: maximumBytes
                )
            }
            return .init(
                identity: res.metadata.identity,
                byteCount: res.metadata.byteCount,
                sha256Digest: SHA256Hex.digest(of: res.data)
            )
        }
    }

    private static func stageAndRename(
        _ data: Data, _ preferred: String, _ allowSuffix: Bool,
        _ chain: WorkspaceAnchoredDirectoryChain, _ parentFD: Int32
    ) throws -> (String, WorkspaceCoherentFileMetadata) {
        try chain.validateNamespace()
        let tempName = ".plainsong-img-\(UUID().uuidString.lowercased()).tmp"
        guard let tempFD = OwnedFD(taking: DarwinFS.openat(
            parentFD, tempName, flags: O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode: 0o644
        )) else { throw Anchored.writeFailure(errorNumber: errno, otherwise: .unreadable) }
        var published = false
        defer { if !published { _ = DarwinFS.unlinkat(parentFD, tempName) } }
        try DarwinFS.writeAllBytes(data, descriptor: tempFD.rawValue)
        guard DarwinFS.syncDescriptor(tempFD.rawValue) == 0 else {
            throw Anchored.writeFailure(errorNumber: errno, otherwise: .durabilityFailed)
        }
        let meta = try Anchored.regularFileMetadata(descriptor: tempFD.rawValue)
        guard meta.byteCount == Int64(data.count) else { throw AnchoredError.unstable }
        try chain.validateNamespace()
        let chosen = try publishExclusive(tempName, preferred, allowSuffix, parentFD)
        published = true
        try Anchored.syncDirectory(parentFD); try chain.validateNamespace()
        let finalEntry = try Anchored.entryIdentity(parentFD, chosen)
        guard finalEntry.isRegularFile,
              finalEntry.identity == meta.identity else { throw AnchoredError.namespaceChanged }
        return (chosen, meta)
    }

    private static func publishExclusive(
        _ tempName: String,
        _ preferred: String,
        _ allowSuffix: Bool,
        _ parentFD: Int32
    ) throws -> String {
        let ns = preferred as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? preferred : ns.deletingPathExtension
        for attempt in 1 ... (allowSuffix ? 1000 : 1) {
            let candidate = attempt == 1 ? preferred :
                (ext.isEmpty ? "\(stem)-\(attempt)" : "\(stem)-\(attempt).\(ext)")
            if DarwinFS
                .renameNoFollow(from: parentFD, tempName, to: parentFD, candidate, flags: UInt32(RENAME_EXCL)) == 0
            {
                return candidate
            }
            let code = errno
            if code == EEXIST, allowSuffix { continue }
            throw Anchored.writeFailure(errorNumber: code, otherwise: .unreadable)
        }
        throw WorkspaceImageAssetStoreError.couldNotCreateAssetFile(preferred)
    }

    private static func removeEmptyDirs(_ relativePaths: [String], under rootAuthority: Authority) {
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
