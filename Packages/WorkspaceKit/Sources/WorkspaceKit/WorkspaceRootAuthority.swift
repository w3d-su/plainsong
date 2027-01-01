import Darwin
import Foundation
import WorkspaceCore

private typealias Anchored = WorkspaceAnchoredFileSystem
private typealias AnchoredError = WorkspaceAnchoredFileSystemError
private typealias Identity = WorkspaceFileSystemIdentity
private typealias Location = WorkspaceFileSystemLocation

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
        let identity: Identity
    }

    public let canonicalRootURL: URL
    public let originalRootURL: URL
    public let securityScopedURL: URL
    let physicalIdentity: WorkspaceFileSystemIdentity
    private let descriptorLifetime: RetainedDescriptor
    private let rootComponentSpellings: [[Substring]]

    /// The exact retained root directory identity for snapshot-authorized namespace mutations.
    public var directoryMutationExpectation: WorkspaceItemMutationExpectation {
        .init(identity: physicalIdentity, kind: .directory)
    }

    public init(rootURL: URL, securityScopedURL: URL? = nil) throws {
        try self.init(rootURL: rootURL, securityScopedURL: securityScopedURL, hooks: .production)
    }

    init(rootURL: URL, securityScopedURL: URL? = nil, hooks: CaptureHooks) throws {
        // Keep the caller's literal URL spelling intact through the capture. The descriptor
        // establishes the canonical physical root below; `standardizedFileURL` would instead
        // normalize an NFC component to NFD before that authority proof even starts.
        _ = try WorkspaceLiteralFileURL.absolutePath(of: rootURL)
        let scoped = securityScopedURL ?? rootURL
        let cap = try SecurityScopedAccess.withAccess(to: scoped) { try Self.captureDescriptor(
            rootURL: rootURL,
            hooks: hooks
        ) }
        originalRootURL = rootURL
        self.securityScopedURL = scoped
        canonicalRootURL = cap.canonicalURL
        rootComponentSpellings = [cap.canonicalURL, rootURL]
            .map { $0.path(percentEncoded: false).splitOnPathSeparator(omittingEmptySubsequences: true) }
        physicalIdentity = cap.identity
        descriptorLifetime = cap.descriptor
    }

    /// Runs descriptor-backed authority construction on a nonisolated utility task.
    public static func capture(rootURL: URL, securityScopedURL: URL? = nil) async throws -> Self {
        try await withCapturedRoot(rootURL: rootURL, securityScopedURL: securityScopedURL) { $0 }
    }

    static func withCapturedRoot<Value: Sendable>(
        rootURL: URL, securityScopedURL: URL? = nil, hooks: CaptureHooks = .production,
        _ operation: @escaping @Sendable (Self) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask(priority: .utility) {
                try Task.checkCancellation()
                let authority = try Self(rootURL: rootURL, securityScopedURL: securityScopedURL, hooks: hooks)
                try Task.checkCancellation()
                return try operation(authority)
            }
            defer { group.cancelAll() }
            do {
                guard let value = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return value
            } catch AnchoredError.cancelled { throw CancellationError() }
        }
    }

    /// Proves that `selectedRootURL` still names this capture's physical root identity.
    ///
    /// Opens the selected spelling under the same follow policy as capture (not a fresh
    /// unrelated `realpath` authority and not a lexical URL comparison) and requires the
    /// opened identity to equal the retained physical identity. Also revalidates the
    /// canonical binding of the retained descriptor.
    public func proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: URL) throws {
        try Anchored.checkCancellation()
        try validateCanonicalBinding()
        try Anchored.checkCancellation()
        let fd = try Self.openDirectory(at: selectedRootURL, noFollow: false)
        guard try Anchored.directoryDescriptorIdentity(fd.rawValue) == physicalIdentity
        else { throw AnchoredError.namespaceChanged }
        try Anchored.checkCancellation()
    }

    public func location(relativePath: String) throws -> WorkspaceFileSystemLocation {
        try WorkspaceFileSystemLocation(
            rootAuthority: self,
            relativePath: relativePath
        )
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

    /// Converts a file URL expressed under either spelling captured for this authority
    /// into its canonical root-relative path without performing filesystem work.
    ///
    /// Reads `fileURL.path(percentEncoded: false)` directly rather than routing through
    /// `standardizedFileURL`, which silently decomposes precomposed Unicode (NFC) into
    /// decomposed form (NFD) via CoreFoundation's file-system-representation bridging. A
    /// retained lexical URL fed back through this function must reproduce its exact bytes;
    /// component-wise splitting on `/` still rejects `..`/collapses `.` via
    /// `normalizedRelativePath` and tolerates redundant slashes without touching Unicode.
    public func relativePath(forFileURL fileURL: URL) throws -> String {
        let comps = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
            .splitOnPathSeparator(omittingEmptySubsequences: true)
        guard let longest = rootComponentSpellings
            .filter({ comps.count > $0.count && zip(comps, $0).allSatisfy { $0.utf8.elementsEqual($1.utf8) } })
            .max(by: { $0.count < $1.count })
        else { throw WorkspaceRootContainmentError.fileOutsideRoot }
        return try WorkspaceRootContainment
            .normalizedRelativePath(comps.dropFirst(longest.count).joined(separator: "/"))
    }

    public func canonicalizedLocation(forFileURL fileURL: URL) throws -> WorkspaceFileSystemLocation {
        try canonicalizedLocation(relativePath: relativePath(forFileURL: fileURL))
    }

    /// Follows aliases once through the retained root descriptor, then returns a no-follow
    /// location for the exact canonical target under this same authority.
    func canonicalizedLocation(relativePath: String) throws -> WorkspaceFileSystemLocation {
        let normalized = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        try validateCanonicalBinding()
        let fd = try descriptorLifetime.withDescriptor { rootFD -> OwnedFD in
            guard let fd =
                OwnedFD(taking: DarwinFS.openat(rootFD, normalized, flags: O_RDONLY | O_CLOEXEC | O_NONBLOCK))
            else {
                throw DarwinFS.openError(parentFD: rootFD, path: normalized, code: errno)
            }
            return fd
        }
        let reportedURL = try Self.descriptorURL(fd.rawValue, isDirectory: false)
        guard let st = DarwinFS.fstat(fd.rawValue) else { throw AnchoredError.unreadable }
        guard DarwinFS.isRegularFile(st) else { throw AnchoredError.notRegularFile }
        // A descriptor of a file with hard links reports whichever name was looked up last, by any process.
        // `st` was read after the path, so with one link left the path cannot be another link's.
        let canonicalPath = st.st_nlink == 1
            ? try self.relativePath(forFileURL: reportedURL)
            : try descriptorLifetime.withDescriptor { try storedPath(of: normalized, from: $0) }
        let loc = try location(relativePath: canonicalPath)
        guard try Anchored.validate(loc).identity == DarwinFS.identity(from: st)
        else { throw AnchoredError.namespaceChanged }
        return loc
    }

    /// The path of the entry that `path` reaches from `directory`: its folder's own path and its stored name.
    private func storedPath(of path: String, from directory: Int32, linksLeft: Int32 = MAXSYMLINKS) throws -> String {
        let leafStart = path.lastPathSeparatorIndex.map { path.utf8.index(after: $0) } ?? path.startIndex
        let folder = leafStart == path.startIndex ? "." : String(path[..<leafStart])
        let leaf = String(path[leafStart...])
        guard linksLeft >= 0,
              let parent = OwnedFD(taking: DarwinFS.openat(directory, folder, flags: O_SEARCH | O_CLOEXEC))
        else { throw AnchoredError.namespaceChanged }
        if let target = DarwinFS.symbolicLinkTarget(parent.rawValue, leaf) {
            return try storedPath(of: target, from: parent.rawValue, linksLeft: linksLeft - 1)
        }
        guard let bytes = try Anchored.storedEntryName(parentDescriptor: parent.rawValue, leaf: leaf),
              let name = DarwinFS.entryName(bytes) else { throw AnchoredError.namespaceChanged }
        return try relativePath(
            forCanonicalDescriptorParentURL: Self.descriptorURL(parent.rawValue, isDirectory: true), leaf: name
        )
    }

    func validateCanonicalBinding() throws {
        try Anchored.checkCancellation()
        guard try descriptorLifetime.withDescriptor(Anchored.directoryDescriptorIdentity) == physicalIdentity else {
            throw AnchoredError.namespaceChanged
        }
        do {
            try Anchored.checkCancellation()
            try Self.verifyCanonicalDirectory(at: canonicalRootURL, expectedIdentity: physicalIdentity)
        } catch is CancellationError {
            throw CancellationError()
        } catch AnchoredError.cancelled {
            throw AnchoredError.cancelled
        } catch {
            throw AnchoredError.namespaceChanged
        }
    }

    /// Borrows the descriptor that defines this retained physical root.
    ///
    /// Callers pass a normalized root-relative path and use `O_NOFOLLOW_ANY` or
    /// `CLONE_NOFOLLOW_ANY` so resolution cannot follow a replaced symlink component. Resolving
    /// the complete path here also avoids committing through a child descriptor that was moved
    /// outside the root after validation. macOS 14 and 15 expose no public "beneath" flag, so an
    /// in-root namespace replacement can still redirect the syscall to another real directory.
    /// Callers must postflight the published identity and report uncertain outcomes as
    /// indeterminate rather than claiming stronger kernel confinement.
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

    static func descriptorURL(_ fd: Int32, isDirectory: Bool) throws -> URL {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard Darwin.proc_pidfdinfo(Darwin.getpid(), fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
            throw AnchoredError.unreadable
        }
        let path = withUnsafePointer(to: &info.pvip.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard path.hasLeadingPathSeparator else { throw AnchoredError.unreadable }
        return WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: isDirectory)
    }
}

private extension WorkspaceFileSystemRootAuthority {
    static func captureDescriptor(rootURL: URL, hooks: CaptureHooks) throws -> CapturedDescriptor {
        try Anchored.checkCancellation()
        let fd = try openDirectory(at: rootURL, noFollow: false)
        hooks.emit(.selectedRootOpened)
        try Anchored.checkCancellation()
        let identity = try Anchored.directoryDescriptorIdentity(fd.rawValue)
        hooks.emit(.identitySampled)
        try Anchored.checkCancellation()
        let canonicalURL = try descriptorURL(fd.rawValue, isDirectory: true)
        hooks.emit(.canonicalPathDerived)
        try Anchored.checkCancellation()
        try verifyCanonicalDirectory(at: canonicalURL, expectedIdentity: identity)
        hooks.emit(.canonicalPathVerified)
        try Anchored.checkCancellation()
        return CapturedDescriptor(descriptor: RetainedDescriptor(fd), canonicalURL: canonicalURL, identity: identity)
    }

    static func verifyCanonicalDirectory(at url: URL, expectedIdentity: Identity) throws {
        let fd = try openDirectory(at: url, noFollow: true)
        guard try Anchored.directoryDescriptorIdentity(fd.rawValue) == expectedIdentity,
              try WorkspaceLiteralFileURL.pathBytesMatch(descriptorURL(fd.rawValue, isDirectory: true), url)
        else { throw AnchoredError.namespaceChanged }
    }

    static func openDirectory(at url: URL, noFollow: Bool) throws -> OwnedFD {
        let flags = O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        let path = try WorkspaceLiteralFileURL.absolutePath(of: url)
        var raw = DarwinFS.openat(AT_FDCWD, path, flags: O_RDONLY | flags)
        if raw < 0, errno == EACCES || errno == EPERM { raw = DarwinFS.openat(AT_FDCWD, path, flags: O_SEARCH | flags) }
        guard let fd = OwnedFD(taking: raw) else {
            throw switch errno {
            case ENOENT: AnchoredError.missing
            case ELOOP: AnchoredError.symbolicLink
            case ENOTDIR: AnchoredError.notRegularFile
            default: AnchoredError.unreadable
            }
        }
        return fd
    }
}
