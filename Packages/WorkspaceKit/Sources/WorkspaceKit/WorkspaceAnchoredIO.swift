import Darwin
import Foundation
import WorkspaceCore

public enum WorkspaceAnchoredFileSystemError: Error, Sendable, Equatable {
    case missing, symbolicLink, notRegularFile, unreadable, changedIdentity, changedContent
    case namespaceChanged, unstable, durabilityFailed, cleanupFailed, cancelled
    case unsupportedVolume, insufficientSpace, readOnlyVolume, writeNotPermitted
}

public enum WorkspaceNoFollowFileWriteExpectation: Sendable, Equatable {
    case existing(WorkspaceFileSystemIdentity)
    case existingContent(WorkspaceFileSystemIdentity, sha256Digest: String)
    case missing, existingOrMissing
}

public enum WorkspaceFileWriteArtifactState: Sendable, Equatable {
    case none
    case retained(WorkspaceFileSystemLocation), removalIndeterminate(WorkspaceFileSystemLocation)
}

public struct WorkspaceNotCommittedFileWrite: Sendable, Equatable {
    public let reason: WorkspaceAnchoredFileSystemError
    public let artifactState: WorkspaceFileWriteArtifactState
    public let retainedArtifactIdentity: WorkspaceFileSystemIdentity?
    public init(
        reason: WorkspaceAnchoredFileSystemError,
        artifactState: WorkspaceFileWriteArtifactState,
        retainedArtifactIdentity: WorkspaceFileSystemIdentity? = nil
    ) {
        self.reason = reason
        self.artifactState = artifactState
        self.retainedArtifactIdentity = retainedArtifactIdentity
    }
}

public struct WorkspaceDurableFileWrite: Sendable, Equatable {
    public let metadata: WorkspaceCoherentFileMetadata
    public let cleanupState: WorkspaceFileWriteArtifactState
    public let sha256Digest: String?
    public init(
        metadata: WorkspaceCoherentFileMetadata,
        cleanupState: WorkspaceFileWriteArtifactState,
        sha256Digest: String? = nil
    ) {
        self.metadata = metadata
        self.cleanupState = cleanupState
        self.sha256Digest = sha256Digest
    }
}

public struct WorkspaceIndeterminateFileWrite: Sendable, Equatable {
    public let reason: WorkspaceAnchoredFileSystemError
    public let preparedMetadata: WorkspaceCoherentFileMetadata?
    public let recoveryArtifact: WorkspaceFileWriteArtifactState
    public init(
        reason: WorkspaceAnchoredFileSystemError,
        preparedMetadata: WorkspaceCoherentFileMetadata?,
        recoveryArtifact: WorkspaceFileWriteArtifactState
    ) {
        self.reason = reason
        self.preparedMetadata = preparedMetadata
        self.recoveryArtifact = recoveryArtifact
    }
}

/// The three states callers must arbitrate explicitly after a transactional write.
public enum WorkspaceFileWriteOutcome: Sendable, Equatable {
    case notCommitted(WorkspaceNotCommittedFileWrite)
    /// The requested bytes are published and `fsync` succeeded for the file and its parent
    /// directory. This is durability at the syscall boundary, not `F_FULLFSYNC`: the drive
    /// may still hold the data in its cache across a sudden power loss
    /// (`docs/workspace-filesystem-contract.md`, "Transactional writes").
    case committedAndDurable(WorkspaceDurableFileWrite)
    case committedButIndeterminate(WorkspaceIndeterminateFileWrite)
}

public enum WorkspaceNoFollowFileWriter {
    @discardableResult
    public static func write(
        _ data: Data, to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation
    ) -> WorkspaceFileWriteOutcome {
        write(.bytes(data), to: location, expecting: expectation, hooks: .production)
    }

    @discardableResult
    public static func write(
        text: String, to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation
    ) -> WorkspaceFileWriteOutcome {
        write(.text(text), to: location, expecting: expectation, hooks: .production)
    }

    @discardableResult
    static func write(
        _ data: Data, to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation, hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> WorkspaceFileWriteOutcome {
        write(.bytes(data), to: location, expecting: expectation, hooks: hooks)
    }

    static func write(
        _ source: WorkspaceAnchoredFileSystem.WriteSource, to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation, hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> WorkspaceFileWriteOutcome {
        WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            WorkspaceAnchoredFileSystem.write(source, to: location, expecting: expectation, hooks: hooks)
        }
    }
}

final class WorkspaceAnchoredDirectoryChain {
    struct Directory {
        let descriptor: Int32
        let componentFromParent: String?
        let identity: WorkspaceFileSystemIdentity
    }

    private(set) var directories: [Directory]
    private let expectedRootIdentity: WorkspaceFileSystemIdentity
    /// Granted root spelling used to re-prove lexical root binding without opening "/".
    private let rootBindingURL: URL

    init(directories: [Directory], expectedRootIdentity: WorkspaceFileSystemIdentity, rootBindingURL: URL) {
        self.directories = directories
        self.expectedRootIdentity = expectedRootIdentity
        self.rootBindingURL = rootBindingURL
    }

    deinit { for dir in directories.reversed() {
        Darwin.close(dir.descriptor)
    } }

    var parentDescriptor: Int32 {
        directories[directories.count - 1].descriptor
    }

    func append(component: String, descriptor: consuming OwnedFD) throws {
        let id = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor.rawValue)
        let entry = try WorkspaceAnchoredFileSystem.entryIdentity(parentDescriptor, component)
        guard entry.isDirectory, entry.identity == id else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        directories.append(.init(descriptor: descriptor.takeRawValue(), componentFromParent: component, identity: id))
    }

    func validateNamespace() throws {
        do {
            // Open root fds follow moved inodes; re-open the granted root spelling
            // (sandbox-allowed) so rename/replace of the lexical root still fails closed
            // without a "/"-anchored ancestor walk.
            try revalidateRootBinding()
            guard directories[0].identity == expectedRootIdentity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            for (idx, dir) in directories.enumerated() {
                guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(dir.descriptor) == dir.identity else {
                    throw WorkspaceAnchoredFileSystemError.namespaceChanged
                }
                guard idx > 0, let comp = dir.componentFromParent else { continue }
                let entry = try WorkspaceAnchoredFileSystem.entryIdentity(directories[idx - 1].descriptor, comp)
                guard entry.isDirectory, entry.identity == dir.identity else {
                    throw WorkspaceAnchoredFileSystemError.namespaceChanged
                }
            }
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw WorkspaceAnchoredFileSystemError.cancelled
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private func revalidateRootBinding() throws {
        // Do not check Task cancellation here: callers place explicit
        // `checkCancellation` around mutation boundaries, and cleanup after a
        // cancelled write must still revalidate open-fd namespace state.
        let path = try WorkspaceLiteralFileURL.absolutePath(of: rootBindingURL)
        // The path ends in "/", where `O_NOFOLLOW` alone would follow a symlink that replaced the root.
        let raw = DarwinFS.openat(AT_FDCWD, path, flags: O_SEARCH | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard let fd = OwnedFD(taking: raw) else {
            guard errno == ENOENT || errno == ENOTDIR || errno == ELOOP else { return }
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue) == expectedRootIdentity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
}

enum WorkspaceAnchoredFileSystem {
    @TaskLocal static var ignoresInheritedTaskCancellation = false

    enum CommitKind: Equatable { case swap, exclusiveCreate }

    enum Event: Equatable {
        case rootAnchored, parentAnchored, namespaceValidated, fileOpened, separateStagingAnchored
        case temporaryFileCreated, temporaryFilePrepared, displacedEntryCaptured
        case willRollback, didRollback, bytesRead, postflight
        case componentOpened(String), willCommit(CommitKind), didCommit(CommitKind), readChunk(Int, Int, Int)
    }

    enum InjectedCall: Hashable {
        case createSiblingTemporary, renameSwap, renameExclusive, afterRenameSwap, afterRenameExclusive
        case captureDisplacedEntry, validateCommittedLeaf, syncCommittedDirectory, unlinkRollbackArtifact
        case syncCleanupDirectory, renameRollback, renameRollbackAfterValidation, unlinkCreatedDestination
        case syncRollbackDirectory, cleanupTemporary, renameQuarantinedArtifactAfterValidation
        case unlinkQuarantinedArtifact, unlinkQuarantinedArtifactAfterValidation
    }

    /// What the destination volume reports about writing to it. A rename capability counts only
    /// when `ATTR_VOL_CAPABILITIES` marks its bit both valid and set.
    struct VolumeWriteCapabilities: Equatable, Sendable {
        let isReadOnly: Bool
        let exclusiveRename: Bool
        let swapRename: Bool
    }

    struct Hooks {
        static let production = Hooks()
        var eventHandler: (@Sendable (Event) -> Void)?
        var injectedFailure: (@Sendable (InjectedCall) -> WorkspaceAnchoredFileSystemError?)?
        var itemReplacementDirectory: (@Sendable (URL) throws -> URL)?
        var volumeWriteCapabilities: (@Sendable (Int32) -> VolumeWriteCapabilities?)?

        var hasTestInstrumentation: Bool {
            eventHandler != nil || injectedFailure != nil
        }

        func emit(_ event: Event) {
            eventHandler?(event)
        }

        func check(_ call: InjectedCall) throws {
            if let error = injectedFailure?(call) { throw error }
        }

        func volumeWriteCapabilities(descriptor: Int32) -> VolumeWriteCapabilities? {
            if let provider = volumeWriteCapabilities { return provider(descriptor) }
            return DarwinFS.volumeWriteCapabilities(descriptor: descriptor)
        }

        func itemReplacementDirectory(for destinationURL: URL) throws -> URL {
            if let provider = itemReplacementDirectory { return try provider(destinationURL) }
            return try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destinationURL, create: true
            )
        }
    }

    struct ReadResult {
        let data: Data
        let metadata: WorkspaceCoherentFileMetadata
    }

    struct DirectoryEntryIdentity: Equatable {
        let identity: WorkspaceFileSystemIdentity
        let fileType: mode_t
        var isDirectory: Bool {
            fileType == S_IFDIR
        }

        var isRegularFile: Bool {
            fileType == S_IFREG
        }
    }

    typealias DirectoryDescriptorChain = WorkspaceAnchoredDirectoryChain

    static func withSecurityScopedAccess<T>(to loc: WorkspaceFileSystemLocation, _ body: () throws -> T) rethrows -> T {
        try SecurityScopedAccess.withAccess(to: loc.securityScopedURL, body)
    }

    static func withScopedParent<T>(
        at loc: WorkspaceFileSystemLocation, hooks: Hooks = .production,
        _ body: (DirectoryDescriptorChain, Int32, String) throws -> T
    ) throws -> T {
        try withSecurityScopedAccess(to: loc) { try withAnchoredParent(at: loc, hooks: hooks, body) }
    }

    static func withAnchoredParent<T>(
        at loc: WorkspaceFileSystemLocation, hooks: Hooks,
        _ body: (DirectoryDescriptorChain, Int32, String) throws -> T
    ) throws -> T {
        try checkCancellation()
        try loc.rootAuthority.validateCanonicalBinding()
        let expectedRootID = loc.rootAuthority.physicalIdentity
        let rootFD = try loc.rootAuthority.withRetainedRootDescriptor { retained -> OwnedFD in
            guard let fd = OwnedFD(taking: Darwin.fcntl(retained, F_DUPFD_CLOEXEC, 0)) else {
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            return fd
        }
        let rootID = try directoryDescriptorIdentity(rootFD.rawValue)
        guard rootID == expectedRootID else { throw WorkspaceAnchoredFileSystemError.changedIdentity }

        let chain = DirectoryDescriptorChain(
            directories: [.init(descriptor: rootFD.takeRawValue(), componentFromParent: nil, identity: rootID)],
            expectedRootIdentity: expectedRootID, rootBindingURL: loc.rootAuthority.canonicalRootURL
        )
        hooks.emit(.rootAnchored)

        let comps = loc.relativePath.splitOnPathSeparator(omittingEmptySubsequences: true).map(String.init)
        guard let leaf = comps.last else { throw WorkspaceAnchoredFileSystemError.missing }
        for comp in comps.dropLast() {
            try checkCancellation()
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            try chain.append(
                component: comp,
                descriptor: openFile(parentDescriptor: chain.parentDescriptor, leaf: comp, flags: flags)
            )
            hooks.emit(.componentOpened(comp))
        }
        try checkCancellation()
        hooks.emit(.parentAnchored)
        try chain.validateNamespace()
        hooks.emit(.namespaceValidated)
        return try body(chain, chain.parentDescriptor, leaf)
    }

    static func validate(_ loc: WorkspaceFileSystemLocation,
                         hooks: Hooks = .production) throws -> WorkspaceCoherentFileMetadata
    {
        try withOpenRegularFile(at: loc, hooks: hooks) { chain, parent, leaf, fd in
            let meta = try regularFileMetadata(descriptor: fd)
            try chain.validateNamespace()
            hooks.emit(.namespaceValidated)
            try validateLeaf(parent, leaf, meta)
            hooks.emit(.postflight)
            let finalMeta = try regularFileMetadata(descriptor: fd)
            try validateLeaf(parent, leaf, finalMeta)
            try chain.validateNamespace()
            return finalMeta
        }
    }

    static func read(_ loc: WorkspaceFileSystemLocation, maximumByteCount: Int?,
                     hooks: Hooks = .production) throws -> ReadResult
    {
        try withOpenRegularFile(at: loc, hooks: hooks) { chain, parent, leaf, fd in
            let before = try regularFileMetadata(descriptor: fd)
            let data = try DarwinFS.readAllBytes(
                descriptor: fd, maximumByteCount: maximumByteCount, hintCapacity: Int(before.byteCount), hooks: hooks
            )
            hooks.emit(.bytesRead)
            let after = try regularFileMetadata(descriptor: fd)
            try chain.validateNamespace()
            hooks.emit(.namespaceValidated)
            try validateLeaf(parent, leaf, after)
            guard before == after, maximumByteCount != nil || after.byteCount == Int64(data.count) else {
                throw WorkspaceAnchoredFileSystemError.unstable
            }
            hooks.emit(.postflight)
            try validateLeaf(parent, leaf, after)
            try chain.validateNamespace()
            let finalMeta = try regularFileMetadata(descriptor: fd)
            guard after == finalMeta else { throw WorkspaceAnchoredFileSystemError.unstable }
            try validateLeaf(parent, leaf, finalMeta)
            try chain.validateNamespace()
            return ReadResult(data: data, metadata: finalMeta)
        }
    }

    /// Opens the whole root-relative path in one call with Darwin's kernel-atomic `O_NOFOLLOW_ANY`. After the last
    /// byte, the path must still name that same file; otherwise a folder swapped during the read would put old text
    /// under the new path. This does not check the root's own name: a caller proves that once for all its reads.
    static func fastReadOnly(
        rootAuthority: WorkspaceFileSystemRootAuthority, relativePath: String, maximumByteCount: Int?,
        hooks: Hooks = .production
    ) throws -> ReadResult {
        let ((data, before), after) = try withFileOpenedByPath(rootAuthority, relativePath) { fd, opened in
            hooks.emit(.fileOpened)
            let data = try DarwinFS.readAllBytes(
                descriptor: fd, maximumByteCount: maximumByteCount, hintCapacity: Int(opened.byteCount), hooks: hooks
            )
            hooks.emit(.bytesRead)
            return (data, opened)
        }
        guard before == after, maximumByteCount != nil || after.byteCount == Int64(data.count) else {
            throw WorkspaceAnchoredFileSystemError.unstable
        }
        return ReadResult(data: data, metadata: after)
    }

    /// `fastReadOnly` without the bytes: only the file's identity matters, so new content is allowed.
    static func fastValidateReadOnly(
        rootAuthority: WorkspaceFileSystemRootAuthority, relativePath: String, hooks: Hooks = .production
    ) throws -> WorkspaceCoherentFileMetadata {
        try withFileOpenedByPath(rootAuthority, relativePath) { _, _ in hooks.emit(.fileOpened) }.proven
    }

    /// Passes `body` the metadata of the opened file and returns the metadata that proved its path afterwards.
    private static func withFileOpenedByPath<T>(
        _ root: WorkspaceFileSystemRootAuthority, _ path: String,
        _ body: (Int32, WorkspaceCoherentFileMetadata) throws -> T
    ) throws -> (value: T, proven: WorkspaceCoherentFileMetadata) {
        try checkCancellation()
        return try root.withRetainedRootDescriptor { rootFD in
            let raw = DarwinFS.openat(rootFD, path, flags: O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard let fd = OwnedFD(taking: raw) else {
                throw DarwinFS.openError(parentFD: rootFD, path: path, code: errno)
            }
            let opened = try regularFileMetadata(descriptor: fd.rawValue)
            let value = try body(fd.rawValue, opened)
            guard let st = DarwinFS.fstatat(rootFD, path, flags: AT_SYMLINK_NOFOLLOW_ANY),
                  DarwinFS.isRegularFile(st), DarwinFS.identity(from: st) == opened.identity
            else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
            return (value, DarwinFS.metadata(from: st))
        }
    }

    private static func withOpenRegularFile<T>(
        at loc: WorkspaceFileSystemLocation, hooks: Hooks,
        _ body: (DirectoryDescriptorChain, Int32, String, Int32) throws -> T
    ) throws -> T {
        try withAnchoredParent(at: loc, hooks: hooks) { chain, parent, leaf in
            try checkCancellation()
            let fd = try openFile(
                parentDescriptor: parent,
                leaf: leaf,
                flags: O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            )
            hooks.emit(.fileOpened)
            return try body(chain, parent, leaf, fd.rawValue)
        }
    }
}
