import Foundation

public extension WorkspaceNoFollowFileInspector {
    /// Bind a delayed write to the destination the user approved. Only absence of the
    /// final name authorizes creation. Stream the original bytes without decoding them.
    static func writeExpectation(
        at location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceNoFollowFileWriteExpectation {
        typealias FileSystem = WorkspaceAnchoredFileSystem
        return try FileSystem.withSecurityScopedAccess(to: location) {
            try FileSystem.withAnchoredParent(at: location, hooks: .production) { chain, parent, leaf in
                let target: FileSystem.WriteTarget
                do {
                    target = try FileSystem.existingWriteTarget(
                        parentDescriptor: parent, leaf: leaf, requiresReadAccess: true, expectedContent: nil
                    )
                } catch WorkspaceAnchoredFileSystemError.missing {
                    try FileSystem.validateMissingName(parentDescriptor: parent, leaf: leaf)
                    try chain.validateNamespace()
                    return .missing
                }
                defer { FileSystem.closeWriteTarget(target) }
                guard case let .existing(descriptor, metadata, _, _) = target else {
                    throw WorkspaceAnchoredFileSystemError.unstable
                }
                let digest = try FileSystem.sha256Digest(descriptor: descriptor)
                guard try FileSystem.regularFileMetadata(descriptor: descriptor) == metadata else {
                    throw WorkspaceAnchoredFileSystemError.unstable
                }
                try FileSystem.revalidateTarget(target, parentDescriptor: parent, leaf: leaf)
                try chain.validateNamespace()
                return .existingContent(metadata.identity, sha256Digest: digest)
            }
        }
    }
}
