import Foundation
import MarkdownCore

public struct MarkdownFile: Sendable, Equatable {
    public let url: URL
    public let text: String
    public let fileKind: FileKind

    public init(url: URL, text: String, fileKind: FileKind) {
        (self.url, self.text, self.fileKind) = (
            url,
            text,
            fileKind
        )
    }
}

public struct MarkdownFileReadResult: Sendable, Equatable {
    public let file: MarkdownFile
    public let metadata: WorkspaceCoherentFileMetadata
    public let sha256Digest: String

    public init(file: MarkdownFile, metadata: WorkspaceCoherentFileMetadata, sha256Digest: String) {
        (self.file, self.metadata, self.sha256Digest) = (file, metadata, sha256Digest)
    }
}

public struct WorkspacePreparedMarkdownSave: Sendable {
    let bytes: Data
    let digest: String
    let previous: WorkspaceSavedText?

    public init(text: String, previousText: String?) {
        self.init(text: text, previousText: previousText, previousSHA256Digest: nil)
    }

    public init(text: String, previousText: String?, previousSHA256Digest: String?) {
        bytes = Data(text.utf8)
        digest = SHA256Hex.digest(of: bytes)
        previous = previousText.map { WorkspaceSavedText($0, knownDigest: previousSHA256Digest) }
    }
}

struct WorkspaceSavedText: Sendable {
    private let text: String
    let sha256Digest: String

    init(_ text: String, knownDigest: String? = nil) {
        var contiguous = text
        if let knownDigest {
            contiguous.makeContiguousUTF8()
            sha256Digest = knownDigest
        } else {
            sha256Digest = contiguous.withUTF8 { SHA256Hex.digest(of: UnsafeRawBufferPointer($0)) }
        }
        self.text = contiguous
    }

    func matches(descriptor: Int32) throws -> Bool {
        var contiguous = text
        return try contiguous.withUTF8 {
            try WorkspaceAnchoredFileSystem.fileContentsMatch(
                descriptor: descriptor,
                expected: UnsafeRawBufferPointer($0)
            )
        }
    }
}

extension WorkspaceAnchoredFileSystem {
    enum OriginalContent {
        case digest(String), text(WorkspaceSavedText)

        func matches(descriptor: Int32) throws -> Bool {
            switch self {
            case let .digest(expected): try WorkspaceAnchoredFileSystem.sha256Digest(descriptor: descriptor) == expected
            case let .text(saved): try saved.matches(descriptor: descriptor)
            }
        }
    }
}

public enum MarkdownFileStoreError: LocalizedError, Equatable {
    case unsupportedExtension(URL), unreadable(URL), unwritable(URL), changedIdentity(URL)
    case unsupportedVolume(URL), insufficientSpace(URL), readOnlyVolume(URL), writeNotPermitted(URL)
    case writeNotCommittedWithCleanupRequired(URL, WorkspaceNotCommittedFileWrite)
    case committedWithCleanupRequired(URL, WorkspaceDurableFileWrite)
    case writeRequiresReconciliation(URL, WorkspaceIndeterminateFileWrite)

    /// The error for a proven non-commit. A remaining artifact is always reported; otherwise a
    /// writer reason the user can act on picks its own case, and any other reason stays
    /// `unwritable`.
    public static func notCommitted(
        _ result: WorkspaceNotCommittedFileWrite, destinationURL: URL
    ) -> MarkdownFileStoreError {
        guard result.artifactState == .none
        else { return .writeNotCommittedWithCleanupRequired(destinationURL, result) }
        return switch result.reason {
        case .unsupportedVolume: .unsupportedVolume(destinationURL)
        case .insufficientSpace: .insufficientSpace(destinationURL)
        case .readOnlyVolume: .readOnlyVolume(destinationURL)
        case .writeNotPermitted: .writeNotPermitted(destinationURL)
        default: .unwritable(destinationURL)
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .unsupportedExtension(url): "\(url.lastPathComponent) is not a supported Markdown or MDX file."
        case let .unreadable(url): "Could not read \(url.lastPathComponent) as UTF-8 Markdown."
        case let .unwritable(url): "Could not save changes to \(url.lastPathComponent)."
        case let .changedIdentity(url): "\(url.lastPathComponent) changed before it could be opened."
        case let .unsupportedVolume(url): Self.refusalText(url, .unsupportedVolume)
        case let .insufficientSpace(url): Self.refusalText(url, .insufficientSpace)
        case let .readOnlyVolume(url): Self.refusalText(url, .readOnlyVolume)
        case let .writeNotPermitted(url): Self.refusalText(url, .writeNotPermitted)
        case let .writeNotCommittedWithCleanupRequired(url, res):
            Self.artifactText(url, res.artifactState, committed: false, reason: res.reason)
        case let .committedWithCleanupRequired(url, res):
            Self.artifactText(url, res.cleanupState, committed: true, reason: nil)
        case let .writeRequiresReconciliation(url, _):
            "\(url.lastPathComponent) may already contain the new bytes and must be reconciled."
        }
    }

    private static func refusalText(_ url: URL, _ reason: WorkspaceAnchoredFileSystemError) -> String {
        let base = "Could not save changes to \(url.lastPathComponent)"
        return refusal(reason).map { "\(base) because \($0.cause). \($0.nextStep)" } ?? "\(base)."
    }

    private static func artifactText(
        _ url: URL, _ state: WorkspaceFileWriteArtifactState, committed: Bool, reason: WorkspaceAnchoredFileSystemError?
    ) -> String {
        let name = url.lastPathComponent
        let outcome = committed
            ? "\(name) was saved"
            : (reason.flatMap(refusal).map { "\(name) was not replaced because \($0.cause)" }
                ?? "\(name) was not replaced")
        return switch state {
        case .none: outcome
        case let .retained(loc): "\(outcome), but a recovery artifact was retained at \(loc.fileURL.path)."
        case let .removalIndeterminate(loc):
            "\(outcome), but removal of the recovery artifact at \(loc.fileURL.path) could not be confirmed."
        }
    }

    private static func refusal(_ reason: WorkspaceAnchoredFileSystemError) -> (cause: String, nextStep: String)? {
        switch reason {
        case .unsupportedVolume:
            (
                "its disk cannot replace files safely",
                "Plainsong saves by swapping in a complete new copy in one step, which disks formatted as exFAT, "
                    + "FAT32, or Mac OS Extended do not support. Copy the file to a folder on your Mac or to an APFS "
                    + "disk and edit it there."
            )
        case .insufficientSpace: ("its disk is full", "Free up space on the disk, then save again.")
        case .readOnlyVolume: ("its disk is read-only", "Copy the file to a folder you can write to and edit it there.")
        case .writeNotPermitted:
            (
                "writing to it is not permitted",
                "The file may be locked, its permissions may have changed, or access to its folder may have been "
                    + "revoked. Check the file with Get Info in the Finder, or open it again."
            )
        default: nil
        }
    }
}

/// Alerts show this text. Without it they would show the number of the case.
extension WorkspaceAnchoredFileSystemError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missing: "The file no longer exists."
        case .symbolicLink: "A symbolic link is in the way."
        case .notRegularFile: "The item is not a regular file."
        case .unreadable: "The file could not be read. Check its permissions with Get Info in the Finder."
        case .changedIdentity, .changedContent, .namespaceChanged, .unstable:
            "The file or its folder changed in the meantime."
        case .durabilityFailed: "The change could not be confirmed on the disk."
        case .cleanupFailed: "A temporary file could not be removed."
        case .cancelled: "The operation was cancelled."
        case .unsupportedVolume: "The disk cannot replace files safely."
        case .insufficientSpace: "The disk is full."
        case .readOnlyVolume: "The disk is read-only."
        case .writeNotPermitted: "Writing to the file is not permitted."
        }
    }
}

public struct MarkdownFileStore: Sendable {
    public init() {}

    public func load(url: URL) throws -> MarkdownFile {
        _ = try Self.fileKind(url)
        do {
            let file = try load(at: WorkspaceFileSystemLocation(fileURL: url))
            return MarkdownFile(url: url, text: file.text, fileKind: file.fileKind)
        } catch { throw MarkdownFileStoreError.unreadable(url) }
    }

    /// Loads through a caller-established root authority, walking every relative path
    /// component with `O_NOFOLLOW` and reading from the same verified descriptor.
    public func load(at location: WorkspaceFileSystemLocation) throws -> MarkdownFile {
        try performLoad(location, expectedID: nil).file
    }

    /// Preserves metadata sampled from the same descriptor that supplied the returned bytes.
    public func loadResult(at location: WorkspaceFileSystemLocation) throws -> MarkdownFileReadResult {
        try performLoad(location, expectedID: nil)
    }

    public func load(
        at location: WorkspaceFileSystemLocation, expecting expectedIdentity: WorkspaceFileSystemIdentity
    ) throws -> MarkdownFileReadResult {
        try performLoad(location, expectedID: expectedIdentity)
    }

    public func save(text: String, to url: URL) throws {
        _ = try Self.fileKind(url)
        do {
            let out = try WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
                try save(text: text, at: WorkspaceFileSystemLocation(fileURL: url), expecting: .existingOrMissing)
            }
            try Self.mapLegacySaveOutcome(out, destinationURL: url)
        } catch let err as MarkdownFileStoreError { throw err } catch { throw MarkdownFileStoreError.unwritable(url) }
    }

    static func mapLegacySaveOutcome(_ outcome: WorkspaceFileWriteOutcome, destinationURL: URL) throws {
        switch outcome {
        case let .committedAndDurable(res):
            if res
                .cleanupState !=
                .none { throw MarkdownFileStoreError.committedWithCleanupRequired(destinationURL, res) }
        case let .notCommitted(res): throw MarkdownFileStoreError.notCommitted(res, destinationURL: destinationURL)
        case let .committedButIndeterminate(ind): throw MarkdownFileStoreError.writeRequiresReconciliation(
                destinationURL,
                ind
            )
        }
    }

    public func save(
        text: String, at location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome {
        _ = try Self.fileKind(location.fileURL)
        return WorkspaceNoFollowFileWriter.write(text: text, to: location, expecting: expectation)
    }

    public func save(
        _ prepared: WorkspacePreparedMarkdownSave, at location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation
    ) throws -> WorkspaceFileWriteOutcome {
        _ = try Self.fileKind(location.fileURL)
        return WorkspaceNoFollowFileWriter.write(
            .prepared(prepared),
            to: location,
            expecting: expectation,
            hooks: .production
        )
    }

    private func performLoad(
        _ loc: WorkspaceFileSystemLocation, expectedID: WorkspaceFileSystemIdentity?
    ) throws -> MarkdownFileReadResult {
        let url = loc.fileURL, kind = try Self.fileKind(url)
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: loc) {
                let res = try WorkspaceAnchoredFileSystem.read(loc, maximumByteCount: nil)
                if let expectedID,
                   res.metadata.identity != expectedID { throw MarkdownFileStoreError.changedIdentity(url) }
                guard let text = String(data: res.data, encoding: .utf8)
                else { throw MarkdownFileStoreError.unreadable(url) }
                return .init(
                    file: .init(url: url, text: text, fileKind: kind),
                    metadata: res.metadata,
                    sha256Digest: SHA256Hex.digest(of: res.data)
                )
            }
        } catch WorkspaceAnchoredFileSystemError.missing {
            throw WorkspaceAnchoredFileSystemError.missing
        } catch let err as MarkdownFileStoreError {
            throw err
        } catch { throw MarkdownFileStoreError.unreadable(url) }
    }

    private static func fileKind(_ url: URL) throws -> FileKind {
        guard let kind = FileKind(url: url) else { throw MarkdownFileStoreError.unsupportedExtension(url) }
        return kind
    }
}
