import Darwin
import Foundation
import WorkspaceCore

public enum ExportArtifactKind: Sendable, Equatable {
    case html, pdf
    public var allowedExtensions: [String] {
        switch self {
        case .html: ["html", "htm"]
        case .pdf: ["pdf"]
        }
    }
}

public enum ExportArtifactDisposition: Sendable, Equatable {
    case createNew
    case replaceConfirmed(WorkspaceFileSystemIdentity)
}

public struct ExportArtifactWriteRequest: ~Copyable, Sendable {
    public let destinationURL: URL
    public let kind: ExportArtifactKind
    public let disposition: ExportArtifactDisposition
    public let bytes: Data

    public init(destinationURL: URL, kind: ExportArtifactKind, disposition: ExportArtifactDisposition, bytes: Data) {
        self.destinationURL = destinationURL; self.kind = kind; self.disposition = disposition; self.bytes = bytes
    }
}

public enum ExportArtifactOwnershipDecision: Sendable, Equatable { case permitted, refused }

extension WorkspaceFileSystemIdentity {
    init(exportStatus status: stat) {
        self = DarwinFS.identity(from: status)
    }
}

public struct ExportArtifactLeafInspection: Sendable, Equatable {
    public let state: WorkspaceNoFollowFileTargetState
    public let canonicalLeafURL: URL
    public let parentIdentity: WorkspaceFileSystemIdentity
    public let volumeIsCaseSensitive: Bool

    public init(
        state: WorkspaceNoFollowFileTargetState, canonicalLeafURL: URL,
        parentIdentity: WorkspaceFileSystemIdentity, volumeIsCaseSensitive: Bool
    ) {
        self.state = state; self.canonicalLeafURL = canonicalLeafURL
        self.parentIdentity = parentIdentity; self.volumeIsCaseSensitive = volumeIsCaseSensitive
    }
}

public typealias ExportArtifactOwnershipCheck = (ExportArtifactLeafInspection) -> ExportArtifactOwnershipDecision

public enum ExportArtifactFailure: Error, Sendable, Equatable {
    case invalidDestinationURL, unsupportedExtension, parentAuthorityUnavailable, symbolicLinkInParentPath
    case symbolicLinkDestination, nonRegularDestination, destinationAlias
    case destinationUnreadable(code: Int32)
    case destinationAlreadyExists, destinationMissing, destinationIdentityChanged, ownedDestination
    case unsupportedVolumeSemantics, stagingDirectoryUnavailable, stagingDirectoryOnDifferentDevice
    case stagingDirectoryInsideDestinationFolder, volumeRootDestination
    case stagingNotPermitted(code: Int32), stagingUnavailable(code: Int32), publicationNotPermitted(code: Int32)
    case coordinationFailed, namespaceChanged, cancelled
    case writeFailed(WorkspaceAnchoredFileSystemError)
}

public enum ExportArtifactResidueContents: Sendable, Equatable { case displacedOriginal, writerBytes, unknown }

public enum ExportArtifactResidue: Sendable, Equatable {
    case none
    case retained(URL, holding: ExportArtifactResidueContents)
    case removalIndeterminate(URL)

    public var url: URL? {
        switch self {
        case .none: nil
        case let .retained(url, _), let .removalIndeterminate(url): url
        }
    }
}

public enum ExportArtifactDestinationState: Sendable, Equatable { case holdsWriterBytes, provenUnchanged, unknown }

public struct ExportArtifactCommit: Sendable, Equatable {
    public let selectedURL: URL
    public let metadata: WorkspaceCoherentFileMetadata
}

public struct ExportArtifactIndeterminateWrite: Sendable, Equatable {
    public let reason: WorkspaceAnchoredFileSystemError
    public let selectedURL: URL
    public let destinationState: ExportArtifactDestinationState
    public let residue: ExportArtifactResidue
    public let stagingURL: URL?
    public let itemReplacementDirectoryURL: URL?
    public let unprovenDirectoryURLs: [URL]
    public let residueIsInPurgeableTemporaryFolder: Bool

    public init(
        reason: WorkspaceAnchoredFileSystemError, selectedURL: URL, destinationState: ExportArtifactDestinationState,
        residue: ExportArtifactResidue, stagingURL: URL?, itemReplacementDirectoryURL: URL?,
        unprovenDirectoryURLs: [URL], residueIsInPurgeableTemporaryFolder: Bool
    ) {
        self.reason = reason; self.selectedURL = selectedURL; self.destinationState = destinationState
        self.residue = residue; self.stagingURL = stagingURL; self
            .itemReplacementDirectoryURL = itemReplacementDirectoryURL
        self.unprovenDirectoryURLs = unprovenDirectoryURLs; self
            .residueIsInPurgeableTemporaryFolder = residueIsInPurgeableTemporaryFolder
    }
}

public enum ExportArtifactWriteOutcome: Sendable, Equatable {
    case committed(ExportArtifactCommit)
    case notCommitted(ExportArtifactFailure)
    case indeterminate(ExportArtifactIndeterminateWrite)
}

public enum ExportArtifactDestinationInspection: Sendable, Equatable {
    case newLeaf
    case existingRegularFile(WorkspaceFileSystemIdentity)
    case refused(ExportArtifactFailure)
}

struct ExportArtifactVolumeCapabilities: Equatable, Sendable {
    let exclusiveRename: Bool
    let exchangeRename: Bool
}

enum ExportArtifactWriterStep: Hashable, Sendable {
    case inspectParent, inspectLeaf, openLeaf, inspectStagingDirectory, canonicalizeStagingDirectory
    case canonicalizeParent, inspectPrivateRoot, inspectFoundationScaffolding, canonicalizePrivateRoot
    case createStaged, writeStaged, chmodStaged, syncStaged, reproveLeaf, coordinate, publish, postflight
    case twoNameProof, reverseSwap, reversalProof, unlinkDisplaced, unlinkStaged, removeStagingDirectory, proveRemoved
}

struct ExportArtifactWriterCall: Equatable, Sendable {
    enum Operation: Equatable, Sendable {
        case fstatat, fullPath, open, getPath, write, fchmod, fsync, rename, unlink, rmdir, coordinate
    }

    let step: ExportArtifactWriterStep
    let operation: Operation
    let path: String
}

struct ExportArtifactSyscallFailure: Error, Equatable { let code: Int32 }

typealias ExportArtifactPathAttributes = DarwinFS.PathAttributes

struct ExportArtifactWriterHooks: Sendable {
    static let production = ExportArtifactWriterHooks()
    let itemReplacementDirectory: (@Sendable (URL) throws -> URL)?
    let volumeCapabilities: (@Sendable (URL) -> ExportArtifactVolumeCapabilities?)?
    let volumeRoot: (@Sendable (URL) -> Bool?)?
    let isUbiquitous: (@Sendable (URL) -> Bool)?
    let fileCoordinator: (@Sendable () -> NSFileCoordinator)?
    let observer: (@Sendable (ExportArtifactWriterCall) -> Void)?
    let kernelPathObserver: (@Sendable (String, [UInt8]) -> Void)?
    let kernelPathOverrideForTesting: (@Sendable (String, [UInt8]) -> [UInt8])?
    let beforeStep: (@Sendable (ExportArtifactWriterStep) -> Void)?
    let injectedFailure: (@Sendable (ExportArtifactWriterStep) -> Int32?)?
    let afterPreflight: (@Sendable () -> Void)?
    let afterPublication: (@Sendable () -> Void)?

    init(
        itemReplacementDirectory: (@Sendable (URL) throws -> URL)? = nil,
        volumeCapabilities: (@Sendable (URL) -> ExportArtifactVolumeCapabilities?)? = nil,
        volumeRoot: (@Sendable (URL) -> Bool?)? = nil,
        isUbiquitous: (@Sendable (URL) -> Bool)? = nil,
        fileCoordinator: (@Sendable () -> NSFileCoordinator)? = nil,
        observer: (@Sendable (ExportArtifactWriterCall) -> Void)? = nil,
        kernelPathObserver: (@Sendable (String, [UInt8]) -> Void)? = nil,
        kernelPathOverrideForTesting: (@Sendable (String, [UInt8]) -> [UInt8])? = nil,
        beforeStep: (@Sendable (ExportArtifactWriterStep) -> Void)? = nil,
        injectedFailure: (@Sendable (ExportArtifactWriterStep) -> Int32?)? = nil,
        afterPreflight: (@Sendable () -> Void)? = nil,
        afterPublication: (@Sendable () -> Void)? = nil
    ) {
        self.itemReplacementDirectory = itemReplacementDirectory; self.volumeCapabilities = volumeCapabilities
        self.volumeRoot = volumeRoot; self.isUbiquitous = isUbiquitous; self.fileCoordinator = fileCoordinator
        self.observer = observer; self.kernelPathObserver = kernelPathObserver
        self.kernelPathOverrideForTesting = kernelPathOverrideForTesting; self.beforeStep = beforeStep
        self.injectedFailure = injectedFailure; self.afterPreflight = afterPreflight; self
            .afterPublication = afterPublication
    }

    func perform(
        _ step: ExportArtifactWriterStep, _ op: ExportArtifactWriterCall.Operation, path: String, _ body: () -> Int32
    ) -> Result<Int32, ExportArtifactSyscallFailure> {
        observer?(ExportArtifactWriterCall(step: step, operation: op, path: path))
        beforeStep?(step)
        if let code = injectedFailure?(step) { return .failure(.init(code: code)) }
        let result = body()
        let code = errno
        return result >= 0 ? .success(result) : .failure(.init(code: code == 0 ? EIO : code))
    }

    func noFollowStatus(
        _ path: String, step: ExportArtifactWriterStep, flags: Int32 = AT_SYMLINK_NOFOLLOW_ANY
    ) -> Result<stat, ExportArtifactSyscallFailure> {
        var status = stat()
        return perform(step, .fstatat, path: path) {
            path.withCStringPreservingErrno { Darwin.fstatat(AT_FDCWD, $0, &status, flags) }
        }.map { _ in status }
    }

    func pathAttributes(
        _ path: String, step: ExportArtifactWriterStep, options: Int32
    ) -> Result<ExportArtifactPathAttributes, ExportArtifactSyscallFailure> {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_FULLPATH)
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 64)
        return perform(step, .fullPath, path: path) {
            buffer.withUnsafeMutableBytes { raw in
                path.withCStringPreservingErrno { Darwin.getattrlist(
                    $0,
                    &request,
                    raw.baseAddress,
                    raw.count,
                    UInt32(options)
                ) }
            }
        }.flatMap { _ in
            buffer.withUnsafeBytes(DarwinFS.PathAttributes.parse).map { .success($0) } ?? .failure(.init(code: EIO))
        }
    }

    func stagingDirectory(for url: URL) throws -> URL {
        if let itemReplacementDirectory { return try itemReplacementDirectory(url) }
        return try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: url,
            create: true
        )
    }

    func capabilities(at url: URL) -> ExportArtifactVolumeCapabilities? {
        if let volumeCapabilities { return volumeCapabilities(url) }
        guard let values = try? url.resourceValues(forKeys: [
            .volumeSupportsExclusiveRenamingKey,
            .volumeSupportsSwapRenamingKey,
        ]) else {
            return nil
        }
        return ExportArtifactVolumeCapabilities(
            exclusiveRename: values.volumeSupportsExclusiveRenaming == true,
            exchangeRename: values.volumeSupportsSwapRenaming == true
        )
    }

    func isVolumeRoot(_ url: URL) -> Bool? {
        volumeRoot?(url) ?? (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume
    }

    func makeFileCoordinator() -> NSFileCoordinator {
        fileCoordinator?() ?? NSFileCoordinator(filePresenter: nil)
    }

    func ubiquitous(_ url: URL) -> Bool {
        isUbiquitous?(url) ?? FileManager.default.isUbiquitousItem(at: url)
    }
}

public enum ExportArtifactWriter {
    public static func inspectDestination(at destinationURL: URL,
                                          kind: ExportArtifactKind) -> ExportArtifactDestinationInspection
    {
        inspectDestination(at: destinationURL, kind: kind, hooks: .production)
    }

    public static func inspectLeaf(at destinationURL: URL)
        -> Result<ExportArtifactLeafInspection, ExportArtifactFailure>
    {
        ExportArtifactSelection.parse(destinationURL, kind: nil).flatMap { sel in
            SecurityScopedAccess.withAccess(to: destinationURL) { inspect(sel, hooks: .production).map(\.inspection) }
        }
    }

    public static func write(
        _ request: consuming ExportArtifactWriteRequest, appPrivateRoot: URL?, ownership: ExportArtifactOwnershipCheck
    ) -> ExportArtifactWriteOutcome {
        write(request, appPrivateRoot: appPrivateRoot, ownership: ownership, hooks: .production)
    }

    static func inspectDestination(
        at destinationURL: URL, kind: ExportArtifactKind, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactDestinationInspection {
        switch ExportArtifactSelection.parse(destinationURL, kind: kind) {
        case let .failure(failure): .refused(failure)
        case let .success(sel):
            SecurityScopedAccess.withAccess(to: destinationURL) {
                switch inspect(sel, hooks: hooks) {
                case let .failure(failure): return .refused(failure)
                case let .success(pre):
                    if let fail = volumeCapabilityFailure(sel, proof: pre.proof, hooks: hooks) { return .refused(fail) }
                    return switch pre.proof.state {
                    case .missing: .newLeaf
                    case let .regular(id): .existingRegularFile(id)
                    }
                }
            }
        }
    }

    static func write(
        _ request: consuming ExportArtifactWriteRequest, appPrivateRoot: URL?,
        ownership: ExportArtifactOwnershipCheck, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactWriteOutcome {
        let destURL = request.destinationURL; let disp = request.disposition; let bytes = request.bytes
        switch ExportArtifactSelection.parse(destURL, kind: request.kind) {
        case let .failure(failure): return .notCommitted(failure)
        case let .success(sel):
            return SecurityScopedAccess.withAccess(to: destURL) {
                performWrite(
                    ExportArtifactWritePlan(bytes: bytes, disposition: disp, appPrivateRoot: appPrivateRoot),
                    selection: sel, ownership: ownership, hooks: hooks
                )
            }
        }
    }
}
