import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    enum WriteSource {
        case text(String)
        case bytes(Data)
        case prepared(WorkspacePreparedMarkdownSave)

        func snapshot() -> (Data, String) {
            switch self {
            case let .text(text):
                let bytes = Data(text.utf8)
                return (bytes, SHA256Hex.digest(of: bytes))
            case let .bytes(data):
                let bytes = data.withUnsafeBytes { Data($0) }
                return (bytes, SHA256Hex.digest(of: bytes))
            case let .prepared(save):
                return (save.bytes, save.digest)
            }
        }

        func originalContent(matching digest: String) -> OriginalContent {
            if case let .prepared(save) = self, let previous = save.previous, previous.sha256Digest == digest {
                return .text(previous)
            }
            return .digest(digest)
        }
    }

    enum WriteTarget {
        case existing(
            descriptor: Int32,
            metadata: WorkspaceCoherentFileMetadata,
            permissions: mode_t,
            expectedContent: OriginalContent?
        )
        case missing
    }

    struct WriteStaging {
        let chain: DirectoryDescriptorChain
        let descriptor: Int32
        let anchor: WorkspaceFileSystemLocation
        let isSeparateDirectory: Bool

        static func sibling(
            of location: WorkspaceFileSystemLocation,
            chain: DirectoryDescriptorChain,
            parentDescriptor: Int32
        ) -> WriteStaging {
            WriteStaging(chain: chain, descriptor: parentDescriptor, anchor: location, isSeparateDirectory: false)
        }

        func location(named name: String) -> WorkspaceFileSystemLocation? {
            anchor.sibling(named: name)
        }

        func validateNamespace(destination chain: DirectoryDescriptorChain) throws {
            try chain.validateNamespace()
            if isSeparateDirectory { try self.chain.validateNamespace() }
        }
    }

    struct PreparedWrite {
        let descriptor: Int32
        let name: String
        let location: WorkspaceFileSystemLocation
        let metadata: WorkspaceCoherentFileMetadata
        let expectedByteCount: Int64
        let expectedSHA256Digest: String
        let expectedBytes: Data
    }

    struct TemporaryPreparationError: Error {
        let reason: WorkspaceAnchoredFileSystemError
        let name: String
        let location: WorkspaceFileSystemLocation
        let descriptor: Int32
        let expectedIdentity: WorkspaceFileSystemIdentity?
        let expectedByteCount: Int64
        let expectedSHA256Digest: String
    }

    struct AnchoredWriteRequest {
        let source: WriteSource
        let location: WorkspaceFileSystemLocation
        let expectation: WorkspaceNoFollowFileWriteExpectation
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let leaf: String
        let hooks: Hooks
    }

    struct WriteCommitContext {
        let prepared: PreparedWrite
        let staging: WriteStaging
        let location: WorkspaceFileSystemLocation
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let leaf: String
        let hooks: Hooks

        var artifactRemovalContext: ArtifactRemovalContext {
            ArtifactRemovalContext(chain: staging.chain, parentDescriptor: staging.descriptor, hooks: hooks)
        }

        var destinationRemovalContext: ArtifactRemovalContext {
            ArtifactRemovalContext(chain: chain, parentDescriptor: parentDescriptor, hooks: hooks)
        }

        func validateNamespaces() throws {
            try staging.validateNamespace(destination: chain)
        }

        func swapStagedNameWithLeaf() -> Int32 {
            WorkspaceAnchoredFileSystem.secureRename(
                from: staging.descriptor, prepared.name, to: parentDescriptor, leaf, flags: UInt32(RENAME_SWAP)
            )
        }
    }

    struct ExistingWriteContext {
        let originalDescriptor: Int32
        let originalMetadata: WorkspaceCoherentFileMetadata
        let expectedContent: OriginalContent?
        let commit: WriteCommitContext
    }

    struct CreatedTemporaryFile {
        let descriptor: Int32
        let name: String
        let location: WorkspaceFileSystemLocation
        let metadata: WorkspaceCoherentFileMetadata
        let expectedBytes: Data
        let expectedByteCount: Int64
        let expectedDigest: String
    }
}
