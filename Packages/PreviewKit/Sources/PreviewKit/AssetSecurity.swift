import Darwin
import Foundation
import MarkdownCore
import OSLog
import PreviewKitContracts

public enum AssetURLResolverError: Error, Equatable {
    case unsupportedScheme
    case emptyPath
    case pathEscapesRoot
}

public struct AssetURLResolver: Sendable {
    private let allowedRoot: URL
    private let canonicalRootPath: String

    public init(allowedRoot: URL) {
        self.allowedRoot = allowedRoot.standardizedFileURL.resolvingSymlinksInPath()
        let raw = self.allowedRoot.path(percentEncoded: false)
        canonicalRootPath = (try? AssetContainment.resolveSymlinksComponentwise(raw, depth: 0))
            ?? AssetContainment.directoryPath(self.allowedRoot)
    }

    public func resolve(_ url: URL) throws -> URL {
        guard url.scheme == "asset" else { throw AssetURLResolverError.unsupportedScheme }
        let host = url.host(percentEncoded: false) ?? ""
        let path = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relative = [host, path].filter { !$0.isEmpty }.joined(separator: "/")
        guard !relative.isEmpty else { throw AssetURLResolverError.emptyPath }
        let joined = allowedRoot.appendingPathComponent(relative, isDirectory: false).standardizedFileURL
        return try AssetContainment.resolveAndVerify(
            joined, allowedRoot: allowedRoot, canonicalRootPath: canonicalRootPath
        )
    }
}

enum AssetContainment {
    static func directoryPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        guard path != "/" else { return path }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// BUG-03 fix: handles root `"/"` without doubling `"//"` and strictly checks path boundary.
    static func isContained(path candidatePath: String, within rootPath: String) -> Bool {
        if rootPath == "/" { return candidatePath.hasPrefix("/") }
        return candidatePath == rootPath || candidatePath.hasPrefix("\(rootPath)/")
    }

    static func fileURL(_ url: URL, isContainedIn allowedRoot: URL) throws -> URL {
        let resolvedRoot = allowedRoot.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoot = try resolveSymlinksComponentwise(resolvedRoot.path(percentEncoded: false), depth: 0)
        return try resolveAndVerify(
            url.standardizedFileURL, allowedRoot: resolvedRoot, canonicalRootPath: canonicalRoot
        )
    }

    /// BUG-03 fix: resolves symlinks componentwise on lexical paths so dangling intermediate symlinks
    /// are followed without macOS `URL.standardizedFileURL` stripping `/private` back off `/private/var`.
    static func resolveAndVerify(_ url: URL, allowedRoot: URL, canonicalRootPath: String) throws -> URL {
        let raw = url.standardizedFileURL.path(percentEncoded: false)
        let candidatePath = try resolveSymlinksComponentwise(raw, depth: 0)
        guard isContained(path: candidatePath, within: canonicalRootPath) else {
            throw AssetURLResolverError.pathEscapesRoot
        }
        var suffix = String(candidatePath.dropFirst(canonicalRootPath == "/" ? 1 : canonicalRootPath.count))
        if suffix.hasPrefix("/") { suffix.removeFirst() }
        return suffix.isEmpty
            ? allowedRoot.standardizedFileURL
            : allowedRoot.appendingPathComponent(suffix, isDirectory: false).standardizedFileURL
    }

    static func resolveSymlinksComponentwise(_ path: String, depth: Int) throws -> String {
        guard depth <= 16 else { throw AssetURLResolverError.pathEscapesRoot }
        let parts = lexicallyStandardized(path).split(separator: "/").map(String.init)
        var current = ""
        for index in parts.indices {
            let next = current + "/" + parts[index]
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                let base = dest.hasPrefix("/") ? dest : (current.isEmpty ? "/\(dest)" : "\(current)/\(dest)")
                let rest = parts[(index + 1)...].joined(separator: "/")
                return try resolveSymlinksComponentwise(rest.isEmpty ? base : "\(base)/\(rest)", depth: depth + 1)
            }
            current = next
        }
        return current.isEmpty ? "/" : current
    }

    private static func lexicallyStandardized(_ path: String) -> String {
        var stack: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." { _ = stack.popLast() } else { stack.append(part) }
        }
        return "/" + stack.joined(separator: "/")
    }

    static func pathRelative(of url: URL, to rootURL: URL) -> String? {
        let rootRaw = rootURL.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let candRaw = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let rootPath = (try? resolveSymlinksComponentwise(rootRaw, depth: 0)) ?? lexicallyStandardized(rootRaw)
        let candidatePath = (try? resolveSymlinksComponentwise(candRaw, depth: 0)) ?? lexicallyStandardized(candRaw)
        guard isContained(path: candidatePath, within: rootPath) else { return nil }
        var rel = String(candidatePath.dropFirst(rootPath == "/" ? 1 : rootPath.count))
        if rel.hasPrefix("/") { rel.removeFirst() }
        while rel.hasSuffix("/") {
            rel.removeLast()
        }
        return rel.isEmpty ? nil : rel
    }
}

enum AssetAuthority {
    static func matches(_ lhs: PreviewAssetAccessContext?, _ rhs: PreviewAssetAccessContext?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): matches(lhs, rhs)
        default: false
        }
    }

    static func matches(_ lhs: PreviewAssetAccessContext, _ rhs: PreviewAssetAccessContext) -> Bool {
        lhs.rootToken == rhs.rootToken
            && lhs.grantIdentity == rhs.grantIdentity
            && lhs.accessGeneration == rhs.accessGeneration
            && AssetContainment.directoryPath(lhs.allowedRoot) == AssetContainment.directoryPath(rhs.allowedRoot)
    }
}

struct AssetReadCapture: Sendable {
    let plainsongRootToken: String
    let access: PreviewAssetAccessContext
    let allowedRoot: URL
    let requestID: UUID
}

struct AssetReadCompletionPermission: Equatable {
    let acceptsDelivery: Bool
    let allowedRoot: URL?
}

struct AssetFenceState {
    let stopped: Bool
    let invalidated: Bool
    let token: String
    let access: PreviewAssetAccessContext?
    let root: URL?
}

enum AssetReadCompletionFence {
    /// LANE07_COMPLETION_FENCE: delivers a read only when token, grant, and generation still match.
    static func permission(captured: AssetReadCapture, current: AssetFenceState) -> AssetReadCompletionPermission {
        let ok = !current.stopped && !current.invalidated
            && captured.plainsongRootToken == current.token
            && AssetAuthority.matches(captured.access, current.access)
        return AssetReadCompletionPermission(acceptsDelivery: ok, allowedRoot: ok ? current.root : nil)
    }
}

enum AssetURLPolicyError: Error, Equatable {
    case unsupportedType(String)
    case missingFileSize
    case fileTooLarge(actualBytes: Int64, maxBytes: Int64)
    case rejectedSVG(SVGImageRejection)
    case kindChangedDuringRead
}

struct AssetURLPolicyResult: Equatable {
    let mimeType: String
    let data: Data
    let contentSecurityPolicy: String?

    init(mimeType: String, data: Data, contentSecurityPolicy: String? = nil) {
        self.mimeType = mimeType; self.data = data; self.contentSecurityPolicy = contentSecurityPolicy
    }
}

enum AssetURLPolicy {
    static let maxAssetBytes = MarkdownImageAssetPolicy.maximumFileSizeBytes
    static func isSVG(_ fileURL: URL) -> Bool {
        fileURL.pathExtension.lowercased() == "svg"
    }

    static func maximumPreviewByteCount(for fileURL: URL) -> Int64 {
        isSVG(fileURL) ? Int64(SVGImageValidator.maximumByteCount) : maxAssetBytes
    }

    static func loadAsset(at fileURL: URL, inside allowedRoot: URL? = nil) throws -> AssetURLPolicyResult {
        let mime = try mimeType(for: fileURL)
        let data = try boundedRegularFileBytes(at: fileURL, inside: allowedRoot, maximumByteCount: Int(maxAssetBytes))
        return AssetURLPolicyResult(mimeType: mime, data: data)
    }

    static func deliveredAsset(data: Data, fileURL: URL) throws -> AssetURLPolicyResult {
        let mime = try mimeType(for: fileURL)
        guard Int64(data.count) <= maxAssetBytes else {
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(data.count), maxBytes: maxAssetBytes)
        }
        return AssetURLPolicyResult(mimeType: mime, data: data)
    }

    static func deliveredPreviewAsset(data: Data, fileURL: URL) throws -> AssetURLPolicyResult {
        guard isSVG(fileURL) else { return try deliveredAsset(data: data, fileURL: fileURL) }
        switch SVGImageValidator.admission(of: data) {
        case .admit:
            return AssetURLPolicyResult(
                mimeType: SVGImageValidator.mimeType, data: data,
                contentSecurityPolicy: SVGImageValidator.contentSecurityPolicy
            )
        case let .reject(.tooLarge(byteCount, maximumByteCount)):
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(byteCount), maxBytes: Int64(maximumByteCount))
        case let .reject(rejection):
            throw AssetURLPolicyError.rejectedSVG(rejection)
        }
    }

    static func mimeType(for fileURL: URL) throws -> String {
        let ext = fileURL.pathExtension.lowercased()
        guard let mime = MarkdownImageAssetPolicy.mimeType(forPathExtension: ext) else {
            throw AssetURLPolicyError.unsupportedType(ext)
        }
        return mime
    }

    /// BUG-03 fix: descriptor-walked `openat(..., O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)` from
    /// `allowedRoot` eliminates intermediate-directory symlink-swap TOCTOU while keeping `O_NONBLOCK`
    /// FIFO protection, `S_IFREG` check, and post-read byte bound in one shared reader.
    static func boundedRegularFileBytes(
        at fileURL: URL, inside allowedRoot: URL? = nil, maximumByteCount: Int
    ) throws -> Data {
        let descriptor = try openRegularDescriptor(at: fileURL, inside: allowedRoot)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw AssetURLPolicyError.missingFileSize }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw AssetURLPolicyError.unsupportedType(fileURL.pathExtension.lowercased())
        }
        let maxBytes = Int64(maximumByteCount)
        guard Int64(status.st_size) <= maxBytes else {
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(status.st_size), maxBytes: maxBytes)
        }
        let data = try handle.read(upToCount: maximumByteCount + 1) ?? Data()
        guard data.count <= maximumByteCount else {
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(data.count), maxBytes: maxBytes)
        }
        return data
    }

    private static func openRegularDescriptor(at fileURL: URL, inside allowedRoot: URL?) throws -> Int32 {
        if let allowedRoot, let rel = AssetContainment.pathRelative(of: fileURL, to: allowedRoot) {
            return try openRelativeDescriptor(rel, inside: allowedRoot)
        }
        let desc = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard desc >= 0 else { throw mapOpenErrno(errno) }
        return desc
    }

    private static func openRelativeDescriptor(_ relativePath: String, inside allowedRoot: URL) throws -> Int32 {
        let rootURL = allowedRoot.standardizedFileURL.resolvingSymlinksInPath()
        let parts = relativePath.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { throw AssetURLResolverError.emptyPath }
        var dirFD = rootURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard dirFD >= 0 else { throw mapOpenErrno(errno) }
        for part in parts.dropLast() {
            let nextFD = part.withCString { openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            let err = errno
            close(dirFD)
            guard nextFD >= 0 else {
                if err == ELOOP || err == ENOTDIR { throw AssetURLResolverError.pathEscapesRoot }
                throw mapOpenErrno(err)
            }
            dirFD = nextFD
        }
        let leafFD = parts.last!.withCString { openat(dirFD, $0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) }
        let err = errno
        close(dirFD)
        guard leafFD >= 0 else {
            if err == ELOOP { throw AssetURLResolverError.pathEscapesRoot }
            throw mapOpenErrno(err)
        }
        return leafFD
    }

    private static func mapOpenErrno(_ err: Int32) -> Error {
        CocoaError(err == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown)
    }
}

enum AssetDeliveryResponse {
    typealias HTTPResponseFactory = (URL, [String: String]) -> HTTPURLResponse?

    static func make(
        url: URL,
        asset: AssetURLPolicyResult,
        httpResponse: HTTPResponseFactory = { url, headers in
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        }
    ) -> URLResponse? {
        if let policy = asset.contentSecurityPolicy {
            return httpResponse(url, [
                "Content-Type": asset.mimeType == SVGImageValidator.mimeType
                    ? SVGImageValidator.contentType : asset.mimeType,
                "Content-Length": String(asset.data.count),
                "Content-Security-Policy": policy,
                "X-Content-Type-Options": "nosniff",
            ])
        }
        return URLResponse(
            url: url, mimeType: asset.mimeType, expectedContentLength: asset.data.count, textEncodingName: nil
        )
    }
}

enum SVGAssetDiagnostics {
    private static let logger = Logger(subsystem: "app.plainsong", category: "SVGPreview")
    static func logRejection(_ reason: SVGImageRejection) {
        logger.debug("SVG rejected: \(String(describing: reason), privacy: .public)")
    }
}

enum AssetFilesystemPreparation {
    struct ContainedAsset: Sendable { let asset: AssetURLPolicyResult; let fileURL: URL }

    static func resolvedAssetURL(_ requestURL: URL, allowedRoot: URL) throws -> URL {
        let resolved = try AssetURLResolver(allowedRoot: allowedRoot).resolve(requestURL)
        if !AssetURLPolicy.isSVG(resolved) { _ = try AssetURLPolicy.mimeType(for: resolved) }
        let maximum = AssetURLPolicy.maximumPreviewByteCount(for: resolved)
        if let size = try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) > maximum {
            throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(size), maxBytes: maximum)
        }
        return resolved
    }

    static func containedAsset(_ bytes: Data, fileURL: URL, requestedURL: URL, root: URL) throws -> ContainedAsset {
        guard AssetURLPolicy.isSVG(fileURL) == AssetURLPolicy.isSVG(requestedURL) else {
            throw AssetURLPolicyError.kindChangedDuringRead
        }
        let contained = try AssetContainment.fileURL(fileURL, isContainedIn: root)
        let asset = try AssetURLPolicy.deliveredPreviewAsset(data: bytes, fileURL: contained)
        return ContainedAsset(asset: asset, fileURL: contained)
    }
}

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
        return PreviewAssetReadResult(
            requestID: request.requestID, coordinatedURL: url, bytes: bytes, access: request.access
        )
    }

    static func svgBytes(at url: URL, maximumByteCount: Int) throws -> Data {
        try mapErrors { try AssetURLPolicy.boundedRegularFileBytes(at: url, maximumByteCount: maximumByteCount) }
    }

    private static func mapErrors<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let err as AssetURLPolicyError {
            throw failure(for: err)
        } catch is AssetURLResolverError {
            throw PreviewAssetReadFailure.outsideRoot
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as PreviewAssetReadFailure {
            throw failure
        } catch {
            throw PreviewAssetReadFailure.providerFailed
        }
    }

    private static func failure(for error: AssetURLPolicyError) -> PreviewAssetReadFailure {
        switch error {
        case .unsupportedType, .kindChangedDuringRead: return .unsupportedType
        case let .rejectedSVG(reason): SVGAssetDiagnostics.logRejection(reason); return .unsupportedType
        case .fileTooLarge: return .tooLarge
        case .missingFileSize: return .providerFailed
        }
    }
}

struct PreviewAssetContext: Equatable { let allowedRoot: URL?; let baseDir: String? }
