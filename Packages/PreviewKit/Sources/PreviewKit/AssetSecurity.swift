import Darwin
import Foundation
import MarkdownCore
import OSLog
import PreviewKitContracts

public enum AssetURLResolverError: Error, Equatable { case unsupportedScheme, emptyPath, pathEscapesRoot }

public struct AssetURLResolver: Sendable {
    private let allowedRoot: URL, canonicalRootPath: String

    public init(allowedRoot: URL) {
        self.allowedRoot = allowedRoot.standardizedFileURL.resolvingSymlinksInPath()
        canonicalRootPath = (try? AssetContainment.canonical(self.allowedRoot.path(percentEncoded: false)))
            ?? AssetContainment.directoryPath(self.allowedRoot)
    }

    public func resolve(_ url: URL) throws -> URL {
        guard url.scheme == "asset" else { throw AssetURLResolverError.unsupportedScheme }
        let path = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rel = [url.host(percentEncoded: false) ?? "", path].filter { !$0.isEmpty }.joined(separator: "/")
        guard !rel.isEmpty else { throw AssetURLResolverError.emptyPath }
        return try AssetContainment.resolveAndVerify(
            allowedRoot.appendingPathComponent(rel, isDirectory: false).standardizedFileURL,
            allowedRoot: allowedRoot, canonicalRootPath: canonicalRootPath
        )
    }
}

enum AssetContainment {
    static func directoryPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// BUG-03: handles root `"/"` without doubling `"//"` and strictly checks path boundary.
    static func isContained(path candidate: String, within root: String) -> Bool {
        root == "/" ? candidate.hasPrefix("/") : candidate == root || candidate.hasPrefix("\(root)/")
    }

    static func fileURL(_ url: URL, isContainedIn allowedRoot: URL) throws -> URL {
        let root = allowedRoot.standardizedFileURL.resolvingSymlinksInPath()
        return try resolveAndVerify(
            url.standardizedFileURL, allowedRoot: root, canonicalRootPath: canonical(root.path(percentEncoded: false))
        )
    }

    /// BUG-03: componentwise symlink resolution avoids `URL.standardizedFileURL` stripping `/private`.
    static func resolveAndVerify(_ url: URL, allowedRoot: URL, canonicalRootPath: String) throws -> URL {
        var candidate = try canonical(url.standardizedFileURL.path(percentEncoded: false)), root = canonicalRootPath
        if !isContained(path: candidate, within: root) {
            (candidate, root) = (spelledOnDisk(candidate), spelledOnDisk(root))
        }
        guard isContained(path: candidate, within: root) else { throw AssetURLResolverError.pathEscapesRoot }
        let suffix = candidate.dropFirst(root == "/" ? 1 : root.count)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return suffix.isEmpty ? allowedRoot.standardizedFileURL
            : allowedRoot.appendingPathComponent(suffix, isDirectory: false).standardizedFileURL
    }

    static func pathRelative(of url: URL, to rootURL: URL) -> String? {
        let best: (URL) -> String = {
            let res = $0.standardizedFileURL.resolvingSymlinksInPath()
            return (try? canonical(res.path(percentEncoded: false))) ?? directoryPath(res)
        }
        let rootPath = best(rootURL), candidatePath = best(url)
        guard isContained(path: candidatePath, within: rootPath) else { return nil }
        let rel = candidatePath.dropFirst(rootPath == "/" ? 1 : rootPath.count)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return rel.isEmpty ? nil : rel
    }

    /// The path with every link followed, also one whose target does not exist. A `..` in a link's target
    /// leaves the folder that the part before it resolves to, so it is not removed from the text first.
    static func canonical(_ path: String) throws -> String {
        var pending = Array(path.split(separator: "/").map(String.init).reversed())
        var resolved: [String] = [], followedLinks = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                _ = resolved.popLast()
                continue
            }
            let next = "/" + (resolved + [part]).joined(separator: "/")
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else {
                resolved.append(part)
                continue
            }
            followedLinks += 1
            guard followedLinks <= MAXSYMLINKS else { throw AssetURLResolverError.pathEscapesRoot }
            if target.hasPrefix("/") { resolved = [] }
            pending += target.split(separator: "/").map(String.init).reversed()
        }
        return "/" + resolved.joined(separator: "/")
    }

    /// A link's target may name the root in another letter case or through `/System/Volumes/Data`. This gives
    /// the file system's own spelling of a `canonical` path. Parts that do not exist stay as they are.
    private static func spelledOnDisk(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        for count in stride(from: parts.count, to: 0, by: -1) {
            let url = URL(fileURLWithPath: "/" + parts.prefix(count).joined(separator: "/"), isDirectory: false)
            guard let found = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else { continue }
            return ([found] + parts.dropFirst(count)).joined(separator: "/")
        }
        return path
    }
}

enum AssetAuthority {
    static func matches(_ lhs: PreviewAssetAccessContext?, _ rhs: PreviewAssetAccessContext?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.rootToken == rhs.rootToken && lhs.grantIdentity == rhs.grantIdentity
            && lhs.accessGeneration == rhs.accessGeneration
            && AssetContainment.directoryPath(lhs.allowedRoot) == AssetContainment.directoryPath(rhs.allowedRoot)
    }
}

enum AssetURLPolicyError: Error, Equatable {
    case unsupportedType(String), missingFileSize, fileTooLarge(actualBytes: Int64, maxBytes: Int64)
    case rejectedSVG(SVGImageRejection), kindChangedDuringRead
}

struct AssetURLPolicyResult: Equatable {
    let mimeType: String, data: Data
    /// Set only for an admitted SVG. Raster responses stay header-less.
    var contentSecurityPolicy: String?
}

enum AssetURLPolicy {
    static let maxAssetBytes = MarkdownImageAssetPolicy.maximumFileSizeBytes
    static func isSVG(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "svg"
    }

    /// Raster files keep the 10 MiB cap. SVG is capped before it is parsed.
    static func maximumPreviewByteCount(for url: URL) -> Int64 {
        isSVG(url) ? Int64(SVGImageValidator.maximumByteCount) : maxAssetBytes
    }

    static func loadAsset(at url: URL, inside allowedRoot: URL? = nil) throws -> AssetURLPolicyResult {
        try .init(
            mimeType: mimeType(for: url),
            data: boundedRegularFileBytes(at: url, inside: allowedRoot, maximumByteCount: Int(maxAssetBytes))
        )
    }

    /// Policy for bytes a reader already returned. The reader cannot skip the
    /// extension allowlist or the post-read byte cap.
    static func deliveredAsset(data: Data, fileURL: URL) throws -> AssetURLPolicyResult {
        let mime = try mimeType(for: fileURL), len = Int64(data.count)
        guard len <= maxAssetBytes else { throw AssetURLPolicyError.fileTooLarge(
            actualBytes: len,
            maxBytes: maxAssetBytes
        ) }
        return .init(mimeType: mime, data: data)
    }

    /// Preview delivery. `loadAsset` stays raster-only so HTML export does not
    /// start accepting SVG in this gate.
    static func deliveredPreviewAsset(data: Data, fileURL: URL) throws -> AssetURLPolicyResult {
        guard isSVG(fileURL) else { return try deliveredAsset(data: data, fileURL: fileURL) }
        switch SVGImageValidator.admission(of: data) {
        case .admit:
            return .init(
                mimeType: SVGImageValidator.mimeType, data: data,
                contentSecurityPolicy: SVGImageValidator.contentSecurityPolicy
            )
        case let .reject(.tooLarge(bytes, max)):
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(bytes), maxBytes: Int64(max))
        case let .reject(rejection): throw AssetURLPolicyError.rejectedSVG(rejection)
        }
    }

    static func mimeType(for fileURL: URL) throws -> String {
        let ext = fileURL.pathExtension.lowercased()
        guard let mime = MarkdownImageAssetPolicy.mimeType(forPathExtension: ext) else {
            throw AssetURLPolicyError.unsupportedType(ext)
        }
        return mime
    }

    /// BUG-03: descriptor-walked `openat(..., O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)` eliminates
    /// symlink-swap TOCTOU while keeping `O_NONBLOCK` FIFO protection, `S_IFREG`, and byte cap.
    static func boundedRegularFileBytes(
        at fileURL: URL, inside allowedRoot: URL? = nil, maximumByteCount: Int
    ) throws -> Data {
        let fd = try openRegularDescriptor(at: fileURL, inside: allowedRoot)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw AssetURLPolicyError.missingFileSize }
        let ext = fileURL.pathExtension.lowercased(), maxB = Int64(maximumByteCount)
        guard st.st_mode & S_IFMT == S_IFREG else { throw AssetURLPolicyError.unsupportedType(ext) }
        guard Int64(st.st_size) <= maxB else {
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(st.st_size), maxBytes: maxB)
        }
        let data = try handle.read(upToCount: maximumByteCount + 1) ?? Data()
        guard data.count <= maximumByteCount else {
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(data.count), maxBytes: maxB)
        }
        return data
    }

    private static func openRegularDescriptor(at fileURL: URL, inside allowedRoot: URL?) throws -> Int32 {
        func openErr(_ err: Int32) -> Error {
            CocoaError(err == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown)
        }
        func openURL(_ url: URL, _ flags: Int32) throws -> Int32 {
            let fd = url.withUnsafeFileSystemRepresentation { $0.map { open($0, flags) } ?? -1 }
            guard fd >= 0 else { throw openErr(errno) }
            return fd
        }
        guard let allowedRoot else { return try openURL(fileURL, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) }
        // The path was inside when it was resolved. A folder of it may be a link to elsewhere now.
        guard let rel = AssetContainment.pathRelative(of: fileURL, to: allowedRoot)
        else { throw AssetURLResolverError.pathEscapesRoot }
        let parts = rel.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { throw AssetURLResolverError.emptyPath }
        // A folder may allow reaching a file in it without allowing a listing (`O_SEARCH`).
        let root = allowedRoot.standardizedFileURL.resolvingSymlinksInPath(), folder = O_DIRECTORY | O_CLOEXEC
        var dirFD = try (try? openURL(root, O_RDONLY | folder)) ?? openURL(root, O_SEARCH | folder)
        for (idx, part) in parts.enumerated() {
            let isLeaf = idx == parts.count - 1
            let flags = O_NOFOLLOW | O_CLOEXEC | (isLeaf ? O_NONBLOCK : O_DIRECTORY)
            var nextFD = openat(dirFD, part, O_RDONLY | flags)
            if nextFD < 0, !isLeaf, errno == EACCES { nextFD = openat(dirFD, part, O_SEARCH | flags) }
            let err = errno
            close(dirFD)
            guard nextFD >= 0 else {
                throw err == ELOOP || (!isLeaf && err == ENOTDIR) ? AssetURLResolverError.pathEscapesRoot : openErr(err)
            }
            dirFD = nextFD
        }
        return dirFD
    }
}

enum AssetDeliveryResponse {
    typealias HTTPResponseFactory = (URL, [String: String]) -> HTTPURLResponse?

    /// Nil only when an asset that needs headers (an admitted SVG) cannot get them. The
    /// caller fails the task: an SVG is never served without its CSP and `nosniff`.
    static func make(
        url: URL, asset: AssetURLPolicyResult,
        httpResponse: HTTPResponseFactory = {
            HTTPURLResponse(url: $0, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: $1)
        }
    ) -> URLResponse? {
        let len = asset.data.count
        guard let policy = asset.contentSecurityPolicy else {
            return URLResponse(url: url, mimeType: asset.mimeType, expectedContentLength: len, textEncodingName: nil)
        }
        let ctype = asset.mimeType == SVGImageValidator.mimeType ? SVGImageValidator.contentType : asset.mimeType
        return httpResponse(url, [
            "Content-Type": ctype, "Content-Length": String(len),
            "Content-Security-Policy": policy, "X-Content-Type-Options": "nosniff",
        ])
    }
}

/// Filesystem work for a preview asset read. This type is not the URL-scheme
/// handler, so symlink resolution and file metadata stay off the main actor.
enum AssetFilesystemPreparation {
    struct ContainedAsset: Sendable { let asset: AssetURLPolicyResult, fileURL: URL }

    /// `requestedURL` chose the byte cap; `fileURL` is what the reader actually read and
    /// chooses the validator. They must agree on being SVG, or neither decision holds.
    static func containedAsset(_ bytes: Data, fileURL: URL, requestedURL: URL, root: URL) throws -> ContainedAsset {
        guard AssetURLPolicy.isSVG(fileURL) == AssetURLPolicy.isSVG(requestedURL) else {
            throw AssetURLPolicyError.kindChangedDuringRead
        }
        let contained = try AssetContainment.fileURL(fileURL, isContainedIn: root)
        return try .init(
            asset: AssetURLPolicy.deliveredPreviewAsset(data: bytes, fileURL: contained),
            fileURL: contained
        )
    }
}

/// Mac direct-read adapter. It does not choose the allowlist: `AssetURLPolicy.boundedRegularFileBytes`
/// checks the opened file's size, then the byte count of what was read.
struct DirectPreviewAssetReader: PreviewAssetReading {
    func read(_ request: PreviewAssetReadRequest) async throws -> PreviewAssetReadResult {
        try Task.checkCancellation()
        let url = request.resolvedURL
        let bytes = try Self.mapErrors {
            if !AssetURLPolicy.isSVG(url) { _ = try AssetURLPolicy.mimeType(for: url) }
            return try AssetURLPolicy.boundedRegularFileBytes(
                at: url, inside: request.access.allowedRoot, maximumByteCount: request.maximumByteCount
            )
        }
        try Task.checkCancellation()
        return .init(requestID: request.requestID, coordinatedURL: url, bytes: bytes, access: request.access)
    }

    /// SVG stays out of `loadAsset` so export remains raster-only. The scheme handler
    /// validates the bytes. The open never blocks (`O_NONBLOCK`, so a FIFO named `x.svg`
    /// cannot stall the read), the descriptor must be a regular file, and at most one
    /// byte past the cap is read, so a file that grows after the size check stays bounded.
    static func svgBytes(at url: URL, maximumByteCount: Int) throws -> Data {
        try mapErrors { try AssetURLPolicy.boundedRegularFileBytes(at: url, maximumByteCount: maximumByteCount) }
    }

    private static func mapErrors<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch is CancellationError { throw CancellationError() } catch {
            throw PreviewAssetReadFailure.mapped(from: error)
        }
    }
}

private let svgLogger = Logger(subsystem: "app.plainsong", category: "SVGPreview")

extension PreviewAssetReadFailure {
    static func mapped(from error: Error) -> PreviewAssetReadFailure {
        switch error {
        case let failure as PreviewAssetReadFailure: return failure
        case AssetURLPolicyError.unsupportedType, AssetURLPolicyError.kindChangedDuringRead: return .unsupportedType
        case let AssetURLPolicyError.rejectedSVG(reason):
            svgLogger.debug("SVG rejected: \(String(describing: reason), privacy: .public)")
            return .unsupportedType
        case AssetURLPolicyError.fileTooLarge: return .tooLarge
        case is AssetURLResolverError: return .outsideRoot
        default: return .providerFailed
        }
    }
}

struct PreviewAssetContext: Equatable { let allowedRoot: URL?, baseDir: String? }
