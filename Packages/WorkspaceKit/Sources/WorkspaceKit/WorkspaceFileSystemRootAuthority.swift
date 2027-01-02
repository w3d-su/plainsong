import Darwin
import Foundation
import WorkspaceCore

/// One immutable filesystem namespace authority captured before an operation begins.
///
/// Capture opens the selected directory exactly once, samples identity from that descriptor,
/// derives the canonical spelling from the same descriptor, and verifies that spelling still
/// names it. The retained descriptor keeps the physical identity alive for the value's lifetime;
/// equality and hashing use only the stable path/identity pair, never the descriptor integer.
public struct WorkspaceFileSystemRootAuthority: Sendable, Hashable {
    enum CaptureEvent: Equatable {
        case selectedRootOpened
        case identitySampled
        case canonicalPathDerived
        case canonicalPathVerified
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
    private let descriptorLifetime: WorkspaceRootDescriptorLifetime
    private let rootComponentSpellings: [[Substring]]

    /// The exact retained root directory identity for snapshot-authorized namespace mutations.
    public var directoryMutationExpectation: WorkspaceItemMutationExpectation {
        WorkspaceItemMutationExpectation(identity: physicalIdentity, kind: .directory)
    }

    public init(rootURL: URL, securityScopedURL: URL? = nil) throws {
        try self.init(
            rootURL: rootURL,
            securityScopedURL: securityScopedURL,
            hooks: .production
        )
    }

    init(
        rootURL: URL,
        securityScopedURL: URL? = nil,
        hooks: CaptureHooks
    ) throws {
        // Keep the caller's literal URL spelling intact through the capture. The descriptor
        // establishes the canonical physical root below; `standardizedFileURL` would instead
        // normalize an NFC component to NFD before that authority proof even starts.
        _ = try WorkspaceLiteralFileURL.absolutePath(of: rootURL)
        let originalRootURL = rootURL
        let scopedURL = securityScopedURL ?? rootURL
        let capture = try SecurityScopedAccess.withAccess(to: scopedURL) {
            try Self.captureDescriptor(rootURL: originalRootURL, hooks: hooks)
        }

        self.originalRootURL = originalRootURL
        self.securityScopedURL = scopedURL
        canonicalRootURL = capture.canonicalRootURL
        rootComponentSpellings = [capture.canonicalRootURL, originalRootURL]
            .map { Self.literalPathComponents($0.path(percentEncoded: false)) }
        physicalIdentity = capture.identity
        descriptorLifetime = WorkspaceRootDescriptorLifetime(descriptor: capture.descriptor)
    }

    /// Only planning uses the current prefix for exact path comparisons and alias resolution.
    /// Reads, result authorities and activation keep the original capture and security scope.
    func searchPlanningRoot() -> Self {
        guard let current = caseRenamedSearchRootURL() else { return self }
        return Self(searchRoot: self, currentURL: current)
    }

    private init(searchRoot: Self, currentURL: URL) {
        canonicalRootURL = currentURL
        originalRootURL = currentURL
        securityScopedURL = searchRoot.securityScopedURL
        rootComponentSpellings = [Self.literalPathComponents(currentURL.path(percentEncoded: false))]
        physicalIdentity = searchRoot.physicalIdentity
        descriptorLifetime = searchRoot.descriptorLifetime
    }

    /// Runs descriptor-backed authority construction on a nonisolated utility task.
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
                    rootURL: rootURL,
                    securityScopedURL: securityScopedURL,
                    hooks: hooks
                )
                try Task.checkCancellation()
                return try operation(authority)
            }
            defer { group.cancelAll() }
            do {
                guard let value = try await group.next() else {
                    throw CancellationError()
                }
                // If cancellation wins after construction, drop the live descriptor-backed value
                // by throwing instead of returning it; deinit closes the retained descriptor.
                try Task.checkCancellation()
                return value
            } catch WorkspaceAnchoredFileSystemError.cancelled {
                throw CancellationError()
            }
        }
    }

    /// Proves that `selectedRootURL` still names this capture's physical root identity.
    ///
    /// Opens the selected spelling under the same follow policy as capture (not a fresh
    /// unrelated `realpath` authority and not a lexical URL comparison) and requires the
    /// opened identity to equal the retained physical identity. Also revalidates the
    /// canonical binding of the retained descriptor.
    public func proveSelectedSpellingNamesCapturedIdentity(
        selectedRootURL: URL
    ) throws {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        try validateCanonicalBinding()
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let descriptor = try Self.openDirectory(at: selectedRootURL, noFollow: false)
        defer { Darwin.close(descriptor) }
        let selectedIdentity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(
            descriptor
        )
        guard selectedIdentity == physicalIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try WorkspaceAnchoredFileSystem.checkCancellation()
    }

    public func location(relativePath: String) throws -> WorkspaceFileSystemLocation {
        try WorkspaceFileSystemLocation(rootAuthority: self, relativePath: relativePath)
    }

    public static func == (
        lhs: WorkspaceFileSystemRootAuthority,
        rhs: WorkspaceFileSystemRootAuthority
    ) -> Bool {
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
        let fileComponents = try Self.literalPathComponents(
            WorkspaceLiteralFileURL.absolutePath(of: fileURL)
        )
        let matchingRootComponents = rootComponentSpellings
            .filter { rootComponents in
                fileComponents.count > rootComponents.count
                    && zip(fileComponents, rootComponents).allSatisfy {
                        $0.utf8.elementsEqual($1.utf8)
                    }
            }
        guard let longestRootComponents = matchingRootComponents.max(by: {
            $0.count < $1.count
        }) else {
            throw WorkspaceRootContainmentError.fileOutsideRoot
        }

        let relativePath = fileComponents.dropFirst(longestRootComponents.count)
            .joined(separator: "/")
        return try WorkspaceRootContainment.normalizedRelativePath(relativePath)
    }

    private static func literalPathComponents(_ path: String) -> [Substring] {
        path.splitOnPathSeparator(omittingEmptySubsequences: true)
    }

    /// Resolves one file URL through this retained authority and returns the exact canonical,
    /// no-follow location. Callers performing this work for UI state must invoke it off-main.
    public func canonicalizedLocation(
        forFileURL fileURL: URL
    ) throws -> WorkspaceFileSystemLocation {
        try canonicalizedLocation(relativePath: relativePath(forFileURL: fileURL))
    }

    /// Follows aliases once through the retained root descriptor, then returns a no-follow
    /// location for the exact canonical target under this same authority.
    func canonicalizedLocation(
        relativePath: String,
        forSearch: Bool = false
    ) throws -> WorkspaceFileSystemLocation {
        let normalizedPath = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        try validateCanonicalBinding()

        let descriptor = try descriptorLifetime.withDescriptor { rootDescriptor in
            let descriptor = normalizedPath.withCStringPreservingErrno {
                Darwin.openat(
                    rootDescriptor,
                    $0,
                    O_RDONLY | O_CLOEXEC | O_NONBLOCK
                )
            }
            guard descriptor >= 0 else {
                throw Self.errorForFailedAliasOpen(
                    rootDescriptor: rootDescriptor,
                    relativePath: normalizedPath,
                    forSearch: forSearch
                )
            }
            return descriptor
        }
        defer { Darwin.close(descriptor) }

        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0 else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        guard WorkspaceCoherentFileReader.isRegularFile(status) else {
            throw WorkspaceAnchoredFileSystemError.notRegularFile
        }
        let openedIdentity = WorkspaceFileSystemIdentity(
            device: UInt64(UInt32(bitPattern: status.st_dev)),
            inode: UInt64(status.st_ino)
        )
        let canonicalFileURL = try Self.descriptorURL(descriptor, isDirectory: false)
        let canonicalRelativePath = try self.relativePath(forFileURL: canonicalFileURL)
        let location = try location(relativePath: canonicalRelativePath)
        // A search can traverse a directory without being able to list it. Prove the
        // resolved path with the same no-follow policy as the subsequent search read.
        let validatedMetadata = forSearch
            ? try WorkspaceAnchoredFileSystem.validateWholePath(location)
            : try WorkspaceAnchoredFileSystem.validate(location)
        guard validatedMetadata.identity == openedIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return location
    }

    func validateCanonicalBinding() throws {
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let retainedIdentity = try descriptorLifetime.withDescriptor { descriptor in
            try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor)
        }
        guard retainedIdentity == physicalIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }

        // Post-capture root-binding loss/replacement is always namespaceChanged. Leaf-level
        // missing/symlink/unreadable must not leak from reopening the canonical root spelling.
        do {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let verificationDescriptor = try Self.openDirectory(
                at: canonicalRootURL,
                noFollow: true
            )
            defer { Darwin.close(verificationDescriptor) }
            let verificationIdentity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(
                verificationDescriptor
            )
            guard verificationIdentity == physicalIdentity,
                  try WorkspaceLiteralFileURL.pathBytesMatch(
                      Self.descriptorURL(verificationDescriptor, isDirectory: true),
                      canonicalRootURL
                  )
            else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw WorkspaceAnchoredFileSystemError.cancelled
        } catch WorkspaceAnchoredFileSystemError.namespaceChanged {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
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
    func withRetainedRootDescriptor<T>(
        _ body: (Int32) throws -> T
    ) rethrows -> T {
        try descriptorLifetime.withDescriptor(body)
    }

    private struct DescriptorCapture {
        let descriptor: Int32
        let canonicalRootURL: URL
        let identity: WorkspaceFileSystemIdentity
    }

    private static func captureDescriptor(
        rootURL: URL,
        hooks: CaptureHooks
    ) throws -> DescriptorCapture {
        // Respects `ignoresInheritedTaskCancellation` so the legacy URL save facade can finish
        // a transaction when its scheduling task is already cancelled. Async `capture(...)`
        // still cancels cooperatively via explicit `Task.checkCancellation` around the group.
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let descriptor = try openDirectory(at: rootURL, noFollow: false)
        var shouldCloseDescriptor = true
        defer {
            if shouldCloseDescriptor {
                Darwin.close(descriptor)
            }
        }
        hooks.emit(.selectedRootOpened)
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor)
        hooks.emit(.identitySampled)
        try WorkspaceAnchoredFileSystem.checkCancellation()
        let canonicalRootURL = try descriptorURL(descriptor, isDirectory: true)
        hooks.emit(.canonicalPathDerived)
        try WorkspaceAnchoredFileSystem.checkCancellation()

        let verificationDescriptor = try openDirectory(at: canonicalRootURL, noFollow: true)
        defer { Darwin.close(verificationDescriptor) }
        let verificationIdentity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(
            verificationDescriptor
        )
        guard verificationIdentity == identity,
              try WorkspaceLiteralFileURL.pathBytesMatch(
                  descriptorURL(verificationDescriptor, isDirectory: true),
                  canonicalRootURL
              )
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        hooks.emit(.canonicalPathVerified)
        try WorkspaceAnchoredFileSystem.checkCancellation()

        shouldCloseDescriptor = false
        return DescriptorCapture(
            descriptor: descriptor,
            canonicalRootURL: canonicalRootURL,
            identity: identity
        )
    }

    private static func openDirectory(at url: URL, noFollow: Bool) throws -> Int32 {
        let flags = O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0)
        let path = try WorkspaceLiteralFileURL.absolutePath(of: url)
        var descriptor = path.withCString { Darwin.open($0, O_RDONLY | flags) }
        if descriptor < 0, errno == EACCES || errno == EPERM {
            // A single-file Powerbox grant permits parent lookup, not directory listing.
            // Keep ordinary read descriptors when available: search-only descriptors retain
            // lookup permission after chmod, which changes cleanup's permission-loss handling.
            descriptor = path.withCString { Darwin.open($0, O_SEARCH | flags) }
        }
        guard descriptor >= 0 else {
            throw switch errno {
            case ENOENT: WorkspaceAnchoredFileSystemError.missing
            case ELOOP: WorkspaceAnchoredFileSystemError.symbolicLink
            case ENOTDIR: WorkspaceAnchoredFileSystemError.notRegularFile
            default: WorkspaceAnchoredFileSystemError.unreadable
            }
        }
        return descriptor
    }

    static func descriptorURL(_ descriptor: Int32, isDirectory: Bool) throws -> URL {
        var information = vnode_fdinfowithpath()
        let result = Darwin.proc_pidfdinfo(
            Darwin.getpid(),
            descriptor,
            PROC_PIDFDVNODEPATHINFO,
            &information,
            Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        )
        guard result == MemoryLayout<vnode_fdinfowithpath>.size else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        let path = withUnsafePointer(to: &information.pvip.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        guard path.hasLeadingPathSeparator else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        return WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: isDirectory)
    }

    private static func errorForFailedAliasOpen(
        rootDescriptor: Int32,
        relativePath: String,
        forSearch: Bool
    ) -> WorkspaceAnchoredFileSystemError {
        let openError = errno
        // Distinguish a dangling alias from a missing snapshot entry. Search must not
        // follow intermediate links again while diagnosing the failed alias open.
        let flags: Int32 = forSearch ? AT_SYMLINK_NOFOLLOW_ANY : AT_SYMLINK_NOFOLLOW
        var status = stat()
        let inspection = relativePath.withCStringPreservingErrno {
            Darwin.fstatat(rootDescriptor, $0, &status, flags)
        }
        if inspection == 0, (status.st_mode & S_IFMT) == S_IFLNK {
            return .symbolicLink
        }
        if forSearch, inspection != 0, errno == ELOOP { return .symbolicLink }
        return WorkspaceAnchoredFileSystem.errorForOpenErrno(openError)
    }
}

private final class WorkspaceRootDescriptorLifetime: @unchecked Sendable {
    private let descriptor: Int32

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        Darwin.close(descriptor)
    }

    func withDescriptor<T>(_ body: (Int32) throws -> T) rethrows -> T {
        try body(descriptor)
    }
}
