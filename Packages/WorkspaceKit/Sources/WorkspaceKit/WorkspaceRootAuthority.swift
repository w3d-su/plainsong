import Darwin
import Foundation
import WorkspaceCore

/// Immutable filesystem namespace authority captured once before an operation begins.
public struct WorkspaceFileSystemRootAuthority: Sendable, Hashable {
    enum CaptureEvent: Equatable {
        case selectedRootOpened, identitySampled, canonicalPathDerived, canonicalPathVerified
    }

    struct CaptureHooks {
        static let production = CaptureHooks()
        var eventHandler: (@Sendable (CaptureEvent) -> Void)?
        func emit(_ event: CaptureEvent) {
            eventHandler?(event)
        }
    }

    fileprivate struct CapturedDescriptor {
        let descriptor: RetainedDescriptor
        let canonicalURL: URL
        let identity: WorkspaceFileSystemIdentity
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
        let captured = try SecurityScopedAccess.withAccess(to: scopedURL) {
            try Self.captureDescriptor(rootURL: rootURL, hooks: hooks)
        }
        originalRootURL = rootURL
        self.securityScopedURL = scopedURL
        canonicalRootURL = captured.canonicalURL
        rootComponentSpellings = [captured.canonicalURL, rootURL]
            .map { $0.path(percentEncoded: false).splitOnPathSeparator(omittingEmptySubsequences: true) }
        physicalIdentity = captured.identity
        descriptorLifetime = captured.descriptor
    }

    public static func capture(
        rootURL: URL, securityScopedURL: URL? = nil
    ) async throws -> WorkspaceFileSystemRootAuthority {
        try await withCapturedRoot(rootURL: rootURL, securityScopedURL: securityScopedURL) { $0 }
    }

    static func withCapturedRoot<Value: Sendable>(
        rootURL: URL, securityScopedURL: URL? = nil, hooks: CaptureHooks = .production,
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
        let fd = try Self.openDirectory(at: selectedRootURL, noFollow: false)
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue) == physicalIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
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
        let fileComps = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
            .splitOnPathSeparator(omittingEmptySubsequences: true)
        guard let longest = rootComponentSpellings
            .filter({ fileComps.count > $0.count && zip(fileComps, $0).allSatisfy { $0.utf8.elementsEqual($1.utf8) } })
            .max(by: { $0.count < $1.count })
        else { throw WorkspaceRootContainmentError.fileOutsideRoot }
        return try WorkspaceRootContainment.normalizedRelativePath(
            fileComps.dropFirst(longest.count).joined(separator: "/")
        )
    }

    public func canonicalizedLocation(forFileURL fileURL: URL) throws -> WorkspaceFileSystemLocation {
        try canonicalizedLocation(relativePath: relativePath(forFileURL: fileURL))
    }

    func canonicalizedLocation(relativePath: String) throws -> WorkspaceFileSystemLocation {
        let normalized = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        try validateCanonicalBinding()
        let fd = try descriptorLifetime.withDescriptor { rootFD -> OwnedFD in
            guard let fd = OwnedFD(taking: DarwinFS.openat(
                rootFD,
                normalized,
                flags: O_RDONLY | O_CLOEXEC | O_NONBLOCK
            ))
            else { throw DarwinFS.openError(parentFD: rootFD, path: normalized, code: errno) }
            return fd
        }
        guard let st = DarwinFS.fstat(fd.rawValue) else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard DarwinFS.isRegularFile(st) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        let loc = try location(relativePath: self.relativePath(forFileURL: Self.descriptorURL(
            fd.rawValue,
            isDirectory: false
        )))
        guard try WorkspaceAnchoredFileSystem.validate(loc).identity == DarwinFS.identity(from: st) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return loc
    }

    func validateCanonicalBinding() throws {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        guard try descriptorLifetime.withDescriptor(WorkspaceAnchoredFileSystem.directoryDescriptorIdentity)
            == physicalIdentity
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        do {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            try Self.verifyCanonicalDirectory(at: canonicalRootURL, expectedIdentity: physicalIdentity)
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
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard Darwin.proc_pidfdinfo(Darwin.getpid(), descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        let path = withUnsafePointer(to: &info.pvip.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard path.hasLeadingPathSeparator else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: isDirectory)
    }
}

private extension WorkspaceFileSystemRootAuthority {
    static func captureDescriptor(rootURL: URL, hooks: CaptureHooks) throws -> CapturedDescriptor {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let fd = try openDirectory(at: rootURL, noFollow: false)
        hooks.emit(.selectedRootOpened)
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue)
        hooks.emit(.identitySampled)
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let canonicalURL = try descriptorURL(fd.rawValue, isDirectory: true)
        hooks.emit(.canonicalPathDerived)
        try WorkspaceAnchoredFileSystem.checkCancellation()
        try verifyCanonicalDirectory(at: canonicalURL, expectedIdentity: identity)
        hooks.emit(.canonicalPathVerified)
        try WorkspaceAnchoredFileSystem.checkCancellation()
        return CapturedDescriptor(descriptor: RetainedDescriptor(fd), canonicalURL: canonicalURL, identity: identity)
    }

    static func verifyCanonicalDirectory(at url: URL, expectedIdentity: WorkspaceFileSystemIdentity) throws {
        let fd = try openDirectory(at: url, noFollow: true)
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue) == expectedIdentity,
              try WorkspaceLiteralFileURL.pathBytesMatch(descriptorURL(fd.rawValue, isDirectory: true), url)
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    static func openDirectory(at url: URL, noFollow: Bool) throws -> OwnedFD {
        let flags = O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        let path = try WorkspaceLiteralFileURL.absolutePath(of: url)
        var raw = DarwinFS.openat(AT_FDCWD, path, flags: O_RDONLY | flags)
        if raw < 0, errno == EACCES || errno == EPERM {
            raw = DarwinFS.openat(AT_FDCWD, path, flags: O_SEARCH | flags)
        }
        guard let fd = OwnedFD(taking: raw) else {
            throw switch errno {
            case ENOENT: WorkspaceAnchoredFileSystemError.missing
            case ELOOP: WorkspaceAnchoredFileSystemError.symbolicLink
            case ENOTDIR: WorkspaceAnchoredFileSystemError.notRegularFile
            default: WorkspaceAnchoredFileSystemError.unreadable
            }
        }
        return fd
    }
}
