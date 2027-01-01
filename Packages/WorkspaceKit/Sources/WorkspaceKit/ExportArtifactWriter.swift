import Darwin
import Foundation
import WorkspaceCore

/// The artifact family one export operation may publish (`docs/export-gates.md` D3/D4).
public enum ExportArtifactKind: Sendable, Equatable {
    case html, pdf
    /// Lowercase ASCII filename extensions accepted for this kind. Comparison is ASCII
    /// case-insensitive; any other extension, or a leaf without a base name, is refused.
    public var allowedExtensions: [String] {
        switch self {
        case .html: ["html", "htm"]
        case .pdf: ["pdf"]
        }
    }
}

/// What the owner approved for the selected leaf.
public enum ExportArtifactDisposition: Sendable, Equatable {
    /// The selected leaf must be proven missing; publication uses `RENAME_EXCL`.
    case createNew
    /// The owner confirmed replacing this exact regular-file identity; publication uses
    /// `RENAME_SWAP` and is refused if any other identity, type, or absence is observed.
    case replaceConfirmed(WorkspaceFileSystemIdentity)
}

/// Exactly one panel URL plus the bytes for exactly one operation.
///
/// The request is non-copyable and `ExportArtifactWriter.write` consumes it, so one request
/// value cannot drive a second write. The writer never bookmarks, caches, or journals the URL.
public struct ExportArtifactWriteRequest: ~Copyable, Sendable {
    public let destinationURL: URL
    public let kind: ExportArtifactKind
    public let disposition: ExportArtifactDisposition
    public let bytes: Data

    public init(destinationURL: URL, kind: ExportArtifactKind, disposition: ExportArtifactDisposition, bytes: Data) {
        self.destinationURL = destinationURL
        self.kind = kind
        self.disposition = disposition
        self.bytes = bytes
    }
}

/// The injected answer from the authoritative App ownership inventory.
public enum ExportArtifactOwnershipDecision: Sendable, Equatable { case permitted, refused }

/// Leaf-path metadata for one selected destination (`docs/export-gates.md` D5, amended
/// 2026-09-29). It is derived without opening, enumerating, or anchoring the chosen folder:
/// - `state` comes from `fstatat(AT_FDCWD, leaf, …, AT_SYMLINK_NOFOLLOW_ANY)`, so no path
///   component may be a symbolic link;
/// - an existing leaf is opened no-follow and its `fcntl(F_GETPATH)` spelling must equal the
///   selected spelling byte for byte, so its whole path is proven canonical. A new leaf does not
///   exist yet, so only its parent is proven: one `getattrlist` observation must report the
///   parent's identity, a directory, and the selected parent spelling byte for byte. The new
///   leaf's own name is the literal selected name. A firmlink, case, or normalization alias of
///   an existing leaf or of the parent therefore never inspects;
/// - `parentIdentity` is the parent path's no-follow `fstatat` identity (metadata only);
/// - `volumeIsCaseSensitive` is the parent URL's `volumeSupportsCaseSensitiveNames`.
public struct ExportArtifactLeafInspection: Sendable, Equatable {
    public let state: WorkspaceNoFollowFileTargetState
    /// The selected leaf spelling as a literal file URL (no Foundation normalization). It is
    /// proven equal to the kernel's spelling in full for an existing leaf, and up to the parent
    /// for a new leaf, whose name is the literal selected name.
    public let canonicalLeafURL: URL
    public let parentIdentity: WorkspaceFileSystemIdentity
    public let volumeIsCaseSensitive: Bool

    public init(
        state: WorkspaceNoFollowFileTargetState, canonicalLeafURL: URL,
        parentIdentity: WorkspaceFileSystemIdentity, volumeIsCaseSensitive: Bool
    ) {
        self.state = state
        self.canonicalLeafURL = canonicalLeafURL
        self.parentIdentity = parentIdentity
        self.volumeIsCaseSensitive = volumeIsCaseSensitive
    }
}

/// Synchronous, non-escaping ownership capability. It receives the writer's own leaf-path
/// inspection of the selected destination.
public typealias ExportArtifactOwnershipCheck = (ExportArtifactLeafInspection) -> ExportArtifactOwnershipDecision

/// Why an operation ended without publishing (or after provably reversing its publication)
/// with no operation entry remaining: the staged file and the item-replacement directory
/// were proven absent.
public enum ExportArtifactFailure: Error, Sendable, Equatable {
    case invalidDestinationURL, unsupportedExtension, parentAuthorityUnavailable, symbolicLinkInParentPath
    case symbolicLinkDestination, nonRegularDestination, destinationAlias
    /// The existing leaf could not be opened to prove its canonical spelling.
    case destinationUnreadable(code: Int32)
    case destinationAlreadyExists, destinationMissing, destinationIdentityChanged, ownedDestination
    case unsupportedVolumeSemantics, stagingDirectoryUnavailable, stagingDirectoryOnDifferentDevice
    case stagingDirectoryInsideDestinationFolder, volumeRootDestination
    case stagingNotPermitted(code: Int32), stagingUnavailable(code: Int32), publicationNotPermitted(code: Int32)
    case coordinationFailed, namespaceChanged, cancelled
    case writeFailed(WorkspaceAnchoredFileSystemError)
}

/// Whose bytes a retained entry held when the writer re-observed it.
public enum ExportArtifactResidueContents: Sendable, Equatable { case displacedOriginal, writerBytes, unknown }

/// An exact path inside the item-replacement directory that may still hold an identity after
/// an uncertain outcome. Writer-owned export outputs are limited to the selected leaf;
/// Foundation shared-ancestor uncertainty is reported separately in `unprovenDirectoryURLs`.
public enum ExportArtifactResidue: Sendable, Equatable {
    /// Every tracked name was proven not to hold the operation identity.
    case none
    /// The expected identity was observed at this exact path, holding these contents.
    case retained(URL, holding: ExportArtifactResidueContents)
    /// Removal could not be proven; this exact path must be inspected before reuse.
    case removalIndeterminate(URL)

    public var url: URL? {
        switch self {
        case .none: nil
        case let .retained(url, _), let .removalIndeterminate(url): url
        }
    }
}

/// What the writer could prove about the selected leaf when it could not report success.
public enum ExportArtifactDestinationState: Sendable, Equatable { case holdsWriterBytes, provenUnchanged, unknown }

public struct ExportArtifactCommit: Sendable, Equatable {
    /// The exact panel URL spelling.
    public let selectedURL: URL
    /// Final metadata sampled from the published leaf by no-follow `fstatat`.
    public let metadata: WorkspaceCoherentFileMetadata
}

/// Committed-but-uncertain or non-committed-with-residue. Never a success and never an
/// identity-atomic non-commit: both identities may remain and are reported by exact path.
public struct ExportArtifactIndeterminateWrite: Sendable, Equatable {
    public let reason: WorkspaceAnchoredFileSystemError
    /// The exact panel URL spelling.
    public let selectedURL: URL
    public let destinationState: ExportArtifactDestinationState
    public let residue: ExportArtifactResidue
    /// The exact staged-file path inside the item-replacement directory, or `nil` when that
    /// name was proven to hold no entry.
    public let stagingURL: URL?
    /// The operation's exact item-replacement directory, or `nil` when it was proven removed.
    public let itemReplacementDirectoryURL: URL?
    /// Exact Foundation scaffolding paths whose pre-operation identity or absence could not be
    /// preserved. These ancestors are not operation-owned and are never removed by the writer.
    public let unprovenDirectoryURLs: [URL]
    /// True when `residue` lies inside the item-replacement directory: a hidden temporary
    /// folder (inside the app container on the internal volume) that the OS may purge. When the
    /// residue holds `.displacedOriginal`, the user must be told to recover it promptly; the
    /// location is not durable.
    public let residueIsInPurgeableTemporaryFolder: Bool

    /// Immutable result construction for App feedback previews and injected outcome tests.
    /// Constructing a report does not grant write authority or execute the writer.
    public init(
        reason: WorkspaceAnchoredFileSystemError, selectedURL: URL, destinationState: ExportArtifactDestinationState,
        residue: ExportArtifactResidue, stagingURL: URL?, itemReplacementDirectoryURL: URL?,
        unprovenDirectoryURLs: [URL], residueIsInPurgeableTemporaryFolder: Bool
    ) {
        self.reason = reason
        self.selectedURL = selectedURL
        self.destinationState = destinationState
        self.residue = residue
        self.stagingURL = stagingURL
        self.itemReplacementDirectoryURL = itemReplacementDirectoryURL
        self.unprovenDirectoryURLs = unprovenDirectoryURLs
        self.residueIsInPurgeableTemporaryFolder = residueIsInPurgeableTemporaryFolder
    }
}

public enum ExportArtifactWriteOutcome: Sendable, Equatable {
    /// Writer bytes are at the selected leaf, and the staged name, any displaced original, and
    /// the item-replacement directory are proven absent.
    case committed(ExportArtifactCommit)
    /// Nothing was published (or a publication was provably reversed) and no operation entry
    /// remains.
    case notCommitted(ExportArtifactFailure)
    case indeterminate(ExportArtifactIndeterminateWrite)
}

/// The panel-time observation a caller needs before choosing a disposition.
public enum ExportArtifactDestinationInspection: Sendable, Equatable {
    case newLeaf
    case existingRegularFile(WorkspaceFileSystemIdentity)
    case refused(ExportArtifactFailure)
}

struct ExportArtifactVolumeCapabilities: Equatable, Sendable {
    let exclusiveRename: Bool
    let exchangeRename: Bool
}

/// Named filesystem boundaries of one export operation. Tests inject an `errno` at a boundary
/// (the real call is skipped and fails with it) or run a race immediately before it.
enum ExportArtifactWriterStep: Hashable, Sendable {
    case inspectParent, inspectLeaf, openLeaf, inspectStagingDirectory, canonicalizeStagingDirectory
    case canonicalizeParent, inspectPrivateRoot, inspectFoundationScaffolding, canonicalizePrivateRoot
    case createStaged, writeStaged, chmodStaged, syncStaged, reproveLeaf, coordinate, publish, postflight
    case twoNameProof, reverseSwap, reversalProof, unlinkDisplaced, unlinkStaged, removeStagingDirectory, proveRemoved
}

/// One path-based filesystem call, recorded so tests can prove exactly what the writer touched.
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

/// Test seams. Production uses Foundation's item-replacement directory, the real volume keys and
/// ubiquity, and no observer or injection.
struct ExportArtifactWriterHooks: Sendable {
    static let production = ExportArtifactWriterHooks()
    /// Returns the item-replacement directory for the exact panel URL.
    var itemReplacementDirectory: (@Sendable (URL) throws -> URL)?
    var volumeCapabilities: (@Sendable (URL) -> ExportArtifactVolumeCapabilities?)?
    /// Answers whether a directory URL is a volume's root; `nil` when it cannot be read.
    var volumeRoot: (@Sendable (URL) -> Bool?)?
    var isUbiquitous: (@Sendable (URL) -> Bool)?
    /// Supplies the coordinator for a ubiquitous destination, so a test can cancel a real one.
    var fileCoordinator: (@Sendable () -> NSFileCoordinator)?
    var observer: (@Sendable (ExportArtifactWriterCall) -> Void)?
    var kernelPathObserver: (@Sendable (String, [UInt8]) -> Void)?
    var kernelPathOverrideForTesting: (@Sendable (String, [UInt8]) -> [UInt8])?
    var beforeStep: (@Sendable (ExportArtifactWriterStep) -> Void)?
    var injectedFailure: (@Sendable (ExportArtifactWriterStep) -> Int32?)?
    var afterPreflight: (@Sendable () -> Void)?
    var afterPublication: (@Sendable () -> Void)?

    /// Runs one boundary: records the call, runs any test race, then either fails with an
    /// injected `errno` or performs the call. `body` returns the raw syscall result; a negative
    /// result is a failure whose `errno` is read immediately.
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

    /// `fstatat(AT_FDCWD, path, …, AT_SYMLINK_NOFOLLOW_ANY)`: no component may be a symlink,
    /// and a symlink leaf is reported as itself. `AT_SYMLINK_NOFOLLOW` is used only for the
    /// item-replacement directory spelling Foundation returned.
    func noFollowStatus(
        _ path: String, step: ExportArtifactWriterStep, flags: Int32 = AT_SYMLINK_NOFOLLOW_ANY
    ) -> Result<stat, ExportArtifactSyscallFailure> {
        var status = stat()
        return perform(step, .fstatat, path: path) {
            path.withCStringPreservingErrno { Darwin.fstatat(AT_FDCWD, $0, &status, flags) }
        }.map { _ in status }
    }

    /// One `getattrlist` observation of an existing entry: its kernel-canonical spelling
    /// (`ATTR_CMN_FULLPATH`) together with its identity (`ATTR_CMN_DEVID`, `ATTR_CMN_FILEID`) and
    /// type (`ATTR_CMN_OBJTYPE`), so the spelling can never belong to a different object than the
    /// identity checked beside it. This is a metadata read: it never opens the entry, so it works
    /// on a directory the process may search but not read (a leaf-only grant's parent).
    func pathAttributes(
        _ path: String, step: ExportArtifactWriterStep, options: Int32
    ) -> Result<ExportArtifactPathAttributes, ExportArtifactSyscallFailure> {
        var req = attrlist()
        req.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        req.commonattr = attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_FULLPATH)
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 64)
        return perform(step, .fullPath, path: path) {
            buffer.withUnsafeMutableBytes { raw in
                path.withCStringPreservingErrno {
                    Darwin.getattrlist($0, &req, raw.baseAddress, raw.count, UInt32(options))
                }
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

    /// Volume keys read from a fresh literal URL, so no cached resource value is reused.
    func capabilities(at url: URL) -> ExportArtifactVolumeCapabilities? {
        if let volumeCapabilities { return volumeCapabilities(url) }
        guard let values = try? url.resourceValues(forKeys: [
            .volumeSupportsExclusiveRenamingKey,
            .volumeSupportsSwapRenamingKey,
        ])
        else { return nil }
        return .init(
            exclusiveRename: values.volumeSupportsExclusiveRenaming == true,
            exchangeRename: values.volumeSupportsSwapRenaming == true
        )
    }

    /// `URLResourceKey.isVolumeKey` from a fresh literal URL: a metadata read of the directory
    /// itself, never an open or an enumeration. `nil` when the value cannot be read.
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

/// One-shot, non-retained artifact writer (`docs/export-gates.md` D5, amended 2026-09-29).
///
/// A save-panel grant covers exactly the chosen leaf, so the writer never opens or enumerates
/// the chosen folder and never gives it a new entry other than the published leaf. It stages
/// one file in a same-device `FileManager` item-replacement directory (below the chosen folder
/// only inside the app-private root), proves the leaf by path with `AT_SYMLINK_NOFOLLOW_ANY`
/// and kernel-canonical spellings, and publishes by exact path with `renameatx_np`
/// `RENAME_EXCL` or `RENAME_SWAP` plus `RENAME_NOFOLLOW_ANY`. It holds no bookmark, journal, session, or recovery
/// authority, never falls back to a direct, copying, or alternate-directory write, and releases
/// every descriptor before returning.
public enum ExportArtifactWriter {
    /// Inspects the selected leaf without writing, for choosing `createNew` or
    /// `replaceConfirmed(identity)` right after the panel returns.
    public static func inspectDestination(
        at destinationURL: URL, kind: ExportArtifactKind
    ) -> ExportArtifactDestinationInspection {
        inspectDestination(at: destinationURL, kind: kind, hooks: .production)
    }

    /// The leaf-path inspection the writer hands its ownership capability, for callers that
    /// must derive the same value independently (the App ownership adapter).
    public static func inspectLeaf(at destinationURL: URL)
        -> Result<ExportArtifactLeafInspection, ExportArtifactFailure>
    {
        ExportArtifactSelection.parse(destinationURL, kind: nil).flatMap { sel in
            SecurityScopedAccess.withAccess(to: destinationURL) { inspect(sel, hooks: .production).map(\.1) }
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
                case let .success((proof, _)):
                    if let fail = volumeCapabilityFailure(sel, proof: proof, hooks: hooks) { return .refused(fail) }
                    return switch proof.state {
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
        let (destURL, disp, bytes) = (request.destinationURL, request.disposition, request.bytes)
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
