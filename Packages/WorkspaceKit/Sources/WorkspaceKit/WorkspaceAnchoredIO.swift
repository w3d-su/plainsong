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
    case missing
    case existingOrMissing
}

public enum WorkspaceFileWriteArtifactState: Sendable, Equatable {
    case none
    case retained(WorkspaceFileSystemLocation)
    case removalIndeterminate(WorkspaceFileSystemLocation)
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

public enum WorkspaceFileWriteOutcome: Sendable, Equatable {
    case notCommitted(WorkspaceNotCommittedFileWrite)
    case committedAndDurable(WorkspaceDurableFileWrite)
    case committedButIndeterminate(WorkspaceIndeterminateFileWrite)
}

public enum WorkspaceNoFollowFileWriter {
    @discardableResult
    public static func write(
        _ data: Data,
        to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation
    ) -> WorkspaceFileWriteOutcome {
        write(.bytes(data), to: location, expecting: expectation, hooks: .production)
    }

    @discardableResult
    public static func write(
        text: String,
        to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation
    ) -> WorkspaceFileWriteOutcome {
        write(.text(text), to: location, expecting: expectation, hooks: .production)
    }

    @discardableResult
    static func write(
        _ data: Data,
        to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> WorkspaceFileWriteOutcome {
        write(.bytes(data), to: location, expecting: expectation, hooks: hooks)
    }

    static func write(
        _ source: WorkspaceAnchoredFileSystem.WriteSource,
        to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) -> WorkspaceFileWriteOutcome {
        WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            WorkspaceAnchoredFileSystem.write(source, to: location, expecting: expectation, hooks: hooks)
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
        case componentOpened(String)
        case willCommit(CommitKind)
        case didCommit(CommitKind)
        case readChunk(Int, Int, Int)
    }

    enum InjectedCall: Hashable {
        case createSiblingTemporary, renameSwap, renameExclusive, afterRenameSwap, afterRenameExclusive
        case captureDisplacedEntry, validateCommittedLeaf, syncCommittedDirectory, unlinkRollbackArtifact
        case syncCleanupDirectory, renameRollback, renameRollbackAfterValidation, unlinkCreatedDestination
        case syncRollbackDirectory, cleanupTemporary, renameQuarantinedArtifactAfterValidation
        case unlinkQuarantinedArtifact, unlinkQuarantinedArtifactAfterValidation
    }

    struct VolumeWriteCapabilities: Equatable, Sendable {
        let isReadOnly: Bool
        let exclusiveRename: Bool
        let swapRename: Bool
    }

    struct Hooks {
        static let production = Hooks()
        let eventHandler: (@Sendable (Event) -> Void)?
        let injectedFailure: (@Sendable (InjectedCall) -> WorkspaceAnchoredFileSystemError?)?
        let itemReplacementDirectoryProvider: (@Sendable (URL) throws -> URL)?
        let volumeWriteCapabilitiesProvider: (@Sendable (Int32) -> VolumeWriteCapabilities?)?

        init(
            eventHandler: (@Sendable (Event) -> Void)? = nil,
            injectedFailure: (@Sendable (InjectedCall) -> WorkspaceAnchoredFileSystemError?)? = nil,
            itemReplacementDirectory: (@Sendable (URL) throws -> URL)? = nil,
            volumeWriteCapabilities: (@Sendable (Int32) -> VolumeWriteCapabilities?)? = nil
        ) {
            self.eventHandler = eventHandler
            self.injectedFailure = injectedFailure
            itemReplacementDirectoryProvider = itemReplacementDirectory
            volumeWriteCapabilitiesProvider = volumeWriteCapabilities
        }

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
            if let volumeWriteCapabilitiesProvider { return volumeWriteCapabilitiesProvider(descriptor) }
            return DarwinFS.volumeWriteCapabilities(descriptor: descriptor)
        }

        func itemReplacementDirectory(for destinationURL: URL) throws -> URL {
            if let itemReplacementDirectoryProvider { return try itemReplacementDirectoryProvider(destinationURL) }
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

    static func withSecurityScopedAccess<T>(to location: WorkspaceFileSystemLocation,
                                            _ body: () throws -> T) rethrows -> T
    {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL, body)
    }

    static func withAnchoredParent<T>(
        at location: WorkspaceFileSystemLocation,
        hooks: Hooks,
        _ body: (DirectoryDescriptorChain, Int32, String) throws -> T
    ) throws -> T {
        try checkCancellation()
        try location.rootAuthority.validateCanonicalBinding()
        let expectedRootIdentity = location.rootAuthority.physicalIdentity
        let rootFD = try location.rootAuthority.withRetainedRootDescriptor { retained in
            let dup = Darwin.fcntl(retained, F_DUPFD_CLOEXEC, 0)
            guard let fd = OwnedFD(taking: dup) else { throw WorkspaceAnchoredFileSystemError.unreadable }
            return fd
        }
        let rootIdentity = try directoryDescriptorIdentity(rootFD.rawValue)
        guard rootIdentity == expectedRootIdentity else { throw WorkspaceAnchoredFileSystemError.changedIdentity }

        let chain = DirectoryDescriptorChain(
            directories: [.init(descriptor: rootFD.takeRawValue(), componentFromParent: nil, identity: rootIdentity)],
            expectedRootIdentity: expectedRootIdentity,
            rootBindingURL: location.rootAuthority.canonicalRootURL
        )
        hooks.emit(.rootAnchored)

        let components = location.relativePath.splitOnPathSeparator(omittingEmptySubsequences: true).map(String.init)
        guard let leaf = components.last else { throw WorkspaceAnchoredFileSystemError.missing }
        for component in components.dropLast() {
            try checkCancellation()
            let next = try openDirectory(parentDescriptor: chain.parentDescriptor, component: component)
            try chain.append(component: component, descriptor: next)
            hooks.emit(.componentOpened(component))
        }
        try checkCancellation()
        hooks.emit(.parentAnchored)
        try chain.validateNamespace()
        hooks.emit(.namespaceValidated)
        return try body(chain, chain.parentDescriptor, leaf)
    }

    static func validate(_ location: WorkspaceFileSystemLocation,
                         hooks: Hooks = .production) throws -> WorkspaceCoherentFileMetadata
    {
        try withAnchoredParent(at: location, hooks: hooks) { chain, parent, leaf in
            try checkCancellation()
            let fd = try openFile(
                parentDescriptor: parent,
                leaf: leaf,
                flags: O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            )
            hooks.emit(.fileOpened)
            let metadata = try regularFileMetadata(descriptor: fd.rawValue)
            try chain.validateNamespace()
            hooks.emit(.namespaceValidated)
            try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: metadata)
            hooks.emit(.postflight)
            let finalMetadata = try regularFileMetadata(descriptor: fd.rawValue)
            try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: finalMetadata)
            try chain.validateNamespace()
            return finalMetadata
        }
    }

    static func read(
        _ location: WorkspaceFileSystemLocation,
        maximumByteCount: Int?,
        hooks: Hooks = .production
    ) throws -> ReadResult {
        try withAnchoredParent(at: location, hooks: hooks) { chain, parent, leaf in
            try checkCancellation()
            let fd = try openFile(
                parentDescriptor: parent,
                leaf: leaf,
                flags: O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
            )
            hooks.emit(.fileOpened)
            let before = try regularFileMetadata(descriptor: fd.rawValue)
            let data = try DarwinFS.readAllBytes(
                descriptor: fd.rawValue,
                maximumByteCount: maximumByteCount,
                hintCapacity: Int(before.byteCount),
                hooks: hooks
            )
            hooks.emit(.bytesRead)
            let after = try regularFileMetadata(descriptor: fd.rawValue)
            try chain.validateNamespace()
            hooks.emit(.namespaceValidated)
            try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: after)
            guard before == after else { throw WorkspaceAnchoredFileSystemError.unstable }
            if maximumByteCount == nil, after.byteCount != Int64(data.count) {
                throw WorkspaceAnchoredFileSystemError.unstable
            }
            hooks.emit(.postflight)
            try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: after)
            try chain.validateNamespace()
            let finalMetadata = try regularFileMetadata(descriptor: fd.rawValue)
            guard after == finalMetadata else { throw WorkspaceAnchoredFileSystemError.unstable }
            try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: finalMetadata)
            try chain.validateNamespace()
            return ReadResult(data: data, metadata: finalMetadata)
        }
    }
}
