import Darwin
import Foundation
import WorkspaceCore

/// One immutable filesystem namespace authority captured before an operation begins.
///
/// Opens the selected directory once, samples physical identity and canonical spelling from that
/// descriptor, verifies that spelling still names it, and retains the descriptor via `OwnedFD`.
public struct WorkspaceFileSystemRootAuthority: Sendable, Hashable {
    enum CaptureEvent: Equatable {
        case selectedRootOpened, identitySampled, canonicalPathDerived, canonicalPathVerified
    }

    struct CaptureHooks {
        static let production = CaptureHooks()
        let eventHandler: (@Sendable (CaptureEvent) -> Void)?
        init(eventHandler: (@Sendable (CaptureEvent) -> Void)? = nil) {
            self.eventHandler = eventHandler
        }

        func emit(_ event: CaptureEvent) {
            eventHandler?(event)
        }
    }

    public let canonicalRootURL: URL
    public let originalRootURL: URL
    public let securityScopedURL: URL
    let physicalIdentity: WorkspaceFileSystemIdentity
    private let descriptorLifetime: RetainedDescriptor
    private let rootComponentSpellings: [[Substring]]

    public var directoryMutationExpectation: WorkspaceItemMutationExpectation {
        WorkspaceItemMutationExpectation(identity: physicalIdentity, kind: .directory)
    }

    public init(rootURL: URL, securityScopedURL: URL? = nil) throws {
        try self.init(rootURL: rootURL, securityScopedURL: securityScopedURL, hooks: .production)
    }

    init(rootURL: URL, securityScopedURL: URL? = nil, hooks: CaptureHooks) throws {
        _ = try WorkspaceLiteralFileURL.absolutePath(of: rootURL)
        let scopedURL = securityScopedURL ?? rootURL
        let capture = try SecurityScopedAccess.withAccess(to: scopedURL) {
            try Self.captureDescriptor(rootURL: rootURL, hooks: hooks)
        }
        originalRootURL = rootURL
        self.securityScopedURL = scopedURL
        canonicalRootURL = capture.canonicalRootURL
        rootComponentSpellings = [capture.canonicalRootURL, rootURL]
            .map { $0.path(percentEncoded: false).splitOnPathSeparator(omittingEmptySubsequences: true) }
        physicalIdentity = capture.identity
        descriptorLifetime = capture.descriptor
    }

    public static func capture(
        rootURL: URL,
        securityScopedURL: URL? = nil
    ) async throws -> WorkspaceFileSystemRootAuthority {
        try await withCapturedRoot(rootURL: rootURL, securityScopedURL: securityScopedURL) { $0 }
    }

    static func withCapturedRoot<Value: Sendable>(
        rootURL: URL,
        securityScopedURL: URL? = nil,
        hooks: CaptureHooks = .production,
        _ operation: @escaping @Sendable (WorkspaceFileSystemRootAuthority) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask(priority: .utility) {
                try Task.checkCancellation()
                let authority = try WorkspaceFileSystemRootAuthority(
                    rootURL: rootURL, securityScopedURL: securityScopedURL, hooks: hooks
                )
                try Task.checkCancellation()
                return try operation(authority)
            }
            defer { group.cancelAll() }
            do {
                guard let value = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return value
            } catch WorkspaceAnchoredFileSystemError.cancelled {
                throw CancellationError()
            }
        }
    }

    public func proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: URL) throws {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        try validateCanonicalBinding()
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let descriptor = try Self.openDirectory(at: selectedRootURL, noFollow: false)
        let selectedIdentity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor.rawValue)
        guard selectedIdentity == physicalIdentity else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        try WorkspaceAnchoredFileSystem.checkCancellation()
    }

    public func location(relativePath: String) throws -> WorkspaceFileSystemLocation {
        try WorkspaceFileSystemLocation(rootAuthority: self, relativePath: relativePath)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        WorkspaceLiteralFileURL.pathBytesMatch(lhs.canonicalRootURL, rhs.canonicalRootURL)
            && lhs.physicalIdentity == rhs.physicalIdentity
    }

    public func hash(into hasher: inout Hasher) {
        for byte in canonicalRootURL.path(percentEncoded: false).utf8 {
            hasher.combine(byte)
        }
        hasher.combine(physicalIdentity)
    }

    public func relativePath(forFileURL fileURL: URL) throws -> String {
        let fileComponents = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
            .splitOnPathSeparator(omittingEmptySubsequences: true)
        guard let longest = rootComponentSpellings
            .filter({ root in
                fileComponents.count > root.count
                    && zip(fileComponents, root).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
            })
            .max(by: { $0.count < $1.count })
        else {
            throw WorkspaceRootContainmentError.fileOutsideRoot
        }
        return try WorkspaceRootContainment.normalizedRelativePath(
            fileComponents.dropFirst(longest.count).joined(separator: "/")
        )
    }

    public func canonicalizedLocation(forFileURL fileURL: URL) throws -> WorkspaceFileSystemLocation {
        try canonicalizedLocation(relativePath: relativePath(forFileURL: fileURL))
    }

    /// Follows aliases once through the retained root descriptor, returning a no-follow canonical
    /// location under this same authority.
    func canonicalizedLocation(relativePath: String) throws -> WorkspaceFileSystemLocation {
        let normalizedPath = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        try validateCanonicalBinding()
        let descriptor = try descriptorLifetime.withDescriptor { rootDescriptor -> OwnedFD in
            let raw = normalizedPath.withCStringPreservingErrno {
                Darwin.openat(rootDescriptor, $0, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            }
            guard let fd = OwnedFD(taking: raw) else {
                throw Self.errorForFailedAliasOpen(rootDescriptor: rootDescriptor, relativePath: normalizedPath)
            }
            return fd
        }
        var status = stat()
        guard Darwin.fstat(descriptor.rawValue, &status) == 0 else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        guard DarwinFS.isRegularFile(status) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        let openedIdentity = DarwinFS.identity(from: status)
        let canonicalURL = try Self.descriptorURL(descriptor.rawValue, isDirectory: false)
        let location = try location(relativePath: self.relativePath(forFileURL: canonicalURL))
        let validated = try WorkspaceAnchoredFileSystem.validate(location)
        guard validated.identity == openedIdentity else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        return location
    }

    func validateCanonicalBinding() throws {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let retainedIdentity = try descriptorLifetime.withDescriptor {
            try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity($0)
        }
        guard retainedIdentity == physicalIdentity else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        do {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let verify = try Self.openDirectory(at: canonicalRootURL, noFollow: true)
            let verifyIdentity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(verify.rawValue)
            guard verifyIdentity == physicalIdentity,
                  try WorkspaceLiteralFileURL.pathBytesMatch(
                      Self.descriptorURL(verify.rawValue, isDirectory: true),
                      canonicalRootURL
                  )
            else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw WorkspaceAnchoredFileSystemError.cancelled
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    func withRetainedRootDescriptor<T: ~Copyable>(_ body: (Int32) throws -> T) rethrows -> T {
        try descriptorLifetime.withDescriptor(body)
    }

    /// Joins a descriptor-derived parent URL and literal leaf without Foundation NFD normalization.
    func relativePath(forCanonicalDescriptorParentURL parentURL: URL, leaf: String) throws -> String {
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(canonicalRootURL.path(percentEncoded: false))
        let parentPath = WorkspaceRootContainment.normalizedDirectoryPath(parentURL.path(percentEncoded: false))
        guard let parentRel = WorkspaceLiteralFileURL.relativePath(of: parentPath, containedIn: rootPath) else {
            throw WorkspaceRootContainmentError.fileOutsideRoot
        }
        return try WorkspaceRootContainment.normalizedRelativePath(parentRel.isEmpty ? leaf : "\(parentRel)/\(leaf)")
    }

    static func descriptorURL(_ descriptor: Int32, isDirectory: Bool) throws -> URL {
        var info = vnode_fdinfowithpath()
        let result = Darwin.proc_pidfdinfo(
            Darwin.getpid(), descriptor, PROC_PIDFDVNODEPATHINFO,
            &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        )
        guard result == MemoryLayout<vnode_fdinfowithpath>.size else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        let path = withUnsafePointer(to: &info.pvip.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard path.hasLeadingPathSeparator else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: isDirectory)
    }

    private static func captureDescriptor(
        rootURL: URL,
        hooks: CaptureHooks
    ) throws -> (descriptor: RetainedDescriptor, canonicalRootURL: URL, identity: WorkspaceFileSystemIdentity) {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let descriptor = try openDirectory(at: rootURL, noFollow: false)
        hooks.emit(.selectedRootOpened)
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor.rawValue)
        hooks.emit(.identitySampled)
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let canonicalURL = try descriptorURL(descriptor.rawValue, isDirectory: true)
        hooks.emit(.canonicalPathDerived)
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let verification = try openDirectory(at: canonicalURL, noFollow: true)
        let verifyIdentity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(verification.rawValue)
        guard verifyIdentity == identity,
              try WorkspaceLiteralFileURL.pathBytesMatch(
                  descriptorURL(verification.rawValue, isDirectory: true),
                  canonicalURL
              )
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        hooks.emit(.canonicalPathVerified)
        try WorkspaceAnchoredFileSystem.checkCancellation()
        return (RetainedDescriptor(descriptor), canonicalURL, identity)
    }

    private static func openDirectory(at url: URL, noFollow: Bool) throws -> OwnedFD {
        let flags = O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        let path = try WorkspaceLiteralFileURL.absolutePath(of: url)
        var raw = path.withCStringPreservingErrno { Darwin.open($0, O_RDONLY | flags) }
        if raw < 0, errno == EACCES || errno == EPERM {
            raw = path.withCStringPreservingErrno { Darwin.open($0, O_SEARCH | flags) }
        }
        guard let descriptor = OwnedFD(taking: raw) else {
            throw switch errno {
            case ENOENT: WorkspaceAnchoredFileSystemError.missing
            case ELOOP: WorkspaceAnchoredFileSystemError.symbolicLink
            case ENOTDIR: WorkspaceAnchoredFileSystemError.notRegularFile
            default: WorkspaceAnchoredFileSystemError.unreadable
            }
        }
        return descriptor
    }

    private static func errorForFailedAliasOpen(
        rootDescriptor: Int32,
        relativePath: String
    ) -> WorkspaceAnchoredFileSystemError {
        let openError = errno
        var status = stat()
        let result = relativePath.withCStringPreservingErrno {
            Darwin.fstatat(rootDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        if result == 0, (status.st_mode & S_IFMT) == S_IFLNK { return .symbolicLink }
        return switch openError {
        case ENOENT, ENOTDIR: .missing
        case ELOOP: .symbolicLink
        default: .unreadable
        }
    }
}

/// A lexical root-relative location permanently bound to one root authority.
public struct WorkspaceFileSystemLocation: Sendable, Hashable {
    public let rootAuthority: WorkspaceFileSystemRootAuthority
    public let relativePath: String
    public let fileURL: URL

    public var rootURL: URL {
        rootAuthority.canonicalRootURL
    }

    public var securityScopedURL: URL {
        rootAuthority.securityScopedURL
    }

    public init(rootURL: URL, relativePath: String, securityScopedURL: URL? = nil) throws {
        try self.init(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: rootURL, securityScopedURL: securityScopedURL),
            relativePath: relativePath
        )
    }

    public init(fileURL: URL) throws {
        let path = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
        let parentURL = try WorkspaceLiteralFileURL.fileURL(
            path: WorkspaceLiteralFileURL.parentPath(of: path),
            isDirectory: true
        )
        try self.init(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: parentURL, securityScopedURL: fileURL),
            relativePath: WorkspaceLiteralFileURL.leafName(of: path)
        )
    }

    init(rootAuthority: WorkspaceFileSystemRootAuthority, relativePath: String) throws {
        let normalized = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        self.rootAuthority = rootAuthority
        self.relativePath = normalized
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(
            rootAuthority.canonicalRootURL.path(percentEncoded: false)
        )
        let fullPath = rootPath == "/" ? "/\(normalized)" : "\(rootPath)/\(normalized)"
        fileURL = WorkspaceLiteralFileURL.fileURL(path: fullPath, isDirectory: false)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rootAuthority == rhs.rootAuthority && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rootAuthority)
        for byte in relativePath.utf8 {
            hasher.combine(byte)
        }
    }

    func sibling(named name: String) -> WorkspaceFileSystemLocation? {
        let components = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard !components.isEmpty else { return nil }
        let parent = components.dropLast().map(String.init)
        return try? WorkspaceFileSystemLocation(
            rootAuthority: rootAuthority,
            relativePath: (parent + [name]).joined(separator: "/")
        )
    }
}

/// Builds and decomposes file URLs without Foundation NFC→NFD normalization.
enum WorkspaceLiteralFileURL {
    private static let literalPathCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )

    static func absolutePath(of fileURL: URL) throws -> String {
        guard fileURL.isFileURL else { throw WorkspaceRootContainmentError.absolutePath(fileURL.absoluteString) }
        let path = fileURL.path(percentEncoded: false)
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        guard !path.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(path) }
        return path
    }

    static func fileURL(path: String, isDirectory: Bool) -> URL {
        precondition(path.hasLeadingPathSeparator, "Filesystem URL paths must be absolute")
        precondition(!path.utf8.contains(0), "Filesystem URL paths may not contain NUL")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: literalPathCharacters)
            ?? path.utf8.map {
                literalPathCharacters.contains(UnicodeScalar($0))
                    ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0)
            }.joined()
        let suffix = isDirectory && path != "/" && !path.hasTrailingPathSeparator ? "/" : ""
        guard let url = URL(string: "file://\(encoded)\(suffix)") else {
            preconditionFailure("Validated filesystem path could not form a lexical file URL")
        }
        return url
    }

    static func parentPath(of path: String) throws -> String {
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        let trimmed = WorkspaceRootContainment.normalizedDirectoryPath(path)
        guard let sep = trimmed.lastPathSeparatorIndex else { throw WorkspaceRootContainmentError.absolutePath(path) }
        return sep == trimmed.startIndex ? "/" : String(trimmed[..<sep])
    }

    static func leafName(of path: String) throws -> String {
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        let trimmed = WorkspaceRootContainment.normalizedDirectoryPath(path)
        guard let sep = trimmed.lastPathSeparatorIndex else { throw WorkspaceRootContainmentError.emptyRelativePath }
        let leaf = String(trimmed[trimmed.utf8.index(after: sep)...])
        guard !leaf.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        return leaf
    }

    static func pathBytesMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL
            && lhs.path(percentEncoded: false).utf8.elementsEqual(rhs.path(percentEncoded: false).utf8)
    }

    static func relativePath(of childPath: String, containedIn rootPath: String) -> String? {
        guard childPath.hasLeadingPathSeparator, rootPath.hasLeadingPathSeparator else { return nil }
        let child = childPath.splitOnPathSeparator(omittingEmptySubsequences: true)
        let root = rootPath.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard child.count >= root.count, zip(child, root).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else {
            return nil
        }
        return child.dropFirst(root.count).joined(separator: "/")
    }
}
