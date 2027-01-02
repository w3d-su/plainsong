import Darwin
import Foundation
import WorkspaceKit

struct EditorImageDirectoryLineage: Equatable, Sendable {
    let rootAuthority: WorkspaceFileSystemRootAuthority
    let components: [String]
    let identities: [WorkspaceFileSystemIdentity]

    static func capture(
        rootAuthority: WorkspaceFileSystemRootAuthority, components: [String]
    ) throws -> Self {
        try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: rootAuthority.originalRootURL)
        var identities: [WorkspaceFileSystemIdentity] = []
        identities.reserveCapacity(components.count + 1)
        try withTransientDirectoryChain(rootAuthority: rootAuthority, components: components) { _, identity in
            identities.append(identity)
        }
        return Self(rootAuthority: rootAuthority, components: components, identities: identities)
    }

    func validateNamespaceBinding() throws {
        try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: rootAuthority.originalRootURL)
        var index = 0
        try Self.withTransientDirectoryChain(rootAuthority: rootAuthority, components: components) { _, identity in
            guard index < identities.count, identities[index] == identity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            index += 1
        }
        guard index == identities.count else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    func hasSameLineage(as other: Self) -> Bool {
        rootAuthority == other.rootAuthority && components.count == other.components.count
            && identities == other.identities
            && zip(components, other.components).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func withTransientDirectoryChain<Result>(
        rootAuthority: WorkspaceFileSystemRootAuthority, components: [String],
        onStep: (Int32, WorkspaceFileSystemIdentity) throws -> Void = { _, _ in },
        body: (Int32) throws -> Result = { _ in () }
    ) throws -> Result {
        var currentFD = rootAuthority.canonicalRootURL.path(percentEncoded: false).withCString {
            Darwin.open($0, O_SEARCH | O_DIRECTORY | O_CLOEXEC)
        }
        guard currentFD >= 0 else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        defer { Darwin.close(currentFD) }

        let rootIdentity = try directoryIdentity(descriptor: currentFD)
        guard rootIdentity == rootAuthority.directoryMutationExpectation.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try onStep(currentFD, rootIdentity)

        for component in components {
            let nextFD = component.withCString {
                Darwin.openat(currentFD, $0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard nextFD >= 0 else {
                let code = errno
                throw (code == ELOOP || code == ENOTDIR) ? WorkspaceAnchoredFileSystemError.symbolicLink
                    : (code == ENOENT ? .missing : .namespaceChanged)
            }
            do { try onStep(nextFD, directoryIdentity(descriptor: nextFD)) } catch {
                Darwin.close(nextFD)
                throw error
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }
        return try body(currentFD)
    }

    static func directoryIdentity(descriptor: Int32) throws -> WorkspaceFileSystemIdentity {
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return WorkspaceFileSystemIdentity(imageStatus: status)
    }

    static func regularFileIdentity(parentDescriptor: Int32, leafName: String) throws -> WorkspaceFileSystemIdentity {
        var status = stat()
        guard leafName.withCString({ Darwin.fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw errno == ENOENT ? WorkspaceAnchoredFileSystemError.missing : .unreadable
        }
        let fileType = status.st_mode & S_IFMT
        if fileType == S_IFLNK { throw WorkspaceAnchoredFileSystemError.symbolicLink }
        guard fileType == S_IFREG else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        return WorkspaceFileSystemIdentity(imageStatus: status)
    }
}

final class EditorImageAssetDocumentAuthority: @unchecked Sendable {
    let location: WorkspaceFileSystemLocation
    let identity: WorkspaceFileSystemIdentity
    let parentLineage: EditorImageDirectoryLineage
    let leafName: String

    var rootAuthority: WorkspaceFileSystemRootAuthority {
        location.rootAuthority
    }

    var currentDirectoryComponents: [String] {
        parentLineage.components
    }

    init(
        location: WorkspaceFileSystemLocation, identity: WorkspaceFileSystemIdentity,
        parentLineage: EditorImageDirectoryLineage, leafName: String
    ) {
        self.location = location
        self.identity = identity
        self.parentLineage = parentLineage
        self.leafName = leafName
    }

    convenience init(
        location: WorkspaceFileSystemLocation, expectedIdentity: WorkspaceFileSystemIdentity? = nil
    ) throws {
        let components = location.relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let leafName = components.last else { throw WorkspaceAnchoredFileSystemError.missing }
        let parentComponents = Array(components.dropLast())
        var identities: [WorkspaceFileSystemIdentity] = []
        identities.reserveCapacity(parentComponents.count + 1)
        try location.rootAuthority.proveSelectedSpellingNamesCapturedIdentity(
            selectedRootURL: location.rootAuthority.originalRootURL
        )
        let leafIdentity = try EditorImageDirectoryLineage.withTransientDirectoryChain(
            rootAuthority: location.rootAuthority, components: parentComponents,
            onStep: { _, identity in identities.append(identity) },
            body: { directory in
                let identity = try EditorImageDirectoryLineage.regularFileIdentity(
                    parentDescriptor: directory, leafName: leafName
                )
                // The reader would report a file that may not be opened as text that is not UTF-8.
                let raw = openEditorImageAssetLeaf(directoryDescriptor: directory, leafName: leafName)
                guard raw >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
                Darwin.close(raw)
                return identity
            }
        )
        if let expectedIdentity, leafIdentity != expectedIdentity {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        let lineage = EditorImageDirectoryLineage(
            rootAuthority: location.rootAuthority, components: parentComponents, identities: identities
        )
        try lineage.validateNamespaceBinding()
        self.init(location: location, identity: leafIdentity, parentLineage: lineage, leafName: leafName)
    }

    func validateNamespaceBinding() throws {
        try parentLineage.rootAuthority.proveSelectedSpellingNamesCapturedIdentity(
            selectedRootURL: parentLineage.rootAuthority.originalRootURL
        )
        var index = 0
        let currentLeafIdentity = try EditorImageDirectoryLineage.withTransientDirectoryChain(
            rootAuthority: parentLineage.rootAuthority, components: parentLineage.components,
            onStep: { _, dirIdentity in
                guard index < parentLineage.identities.count, parentLineage.identities[index] == dirIdentity else {
                    throw WorkspaceAnchoredFileSystemError.namespaceChanged
                }
                index += 1
            },
            body: { try EditorImageDirectoryLineage.regularFileIdentity(parentDescriptor: $0, leafName: leafName) }
        )
        guard index == parentLineage.identities.count, currentLeafIdentity == identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    /// Proves the bytes of the file this authority names, opening it only for the read.
    func contentProof() throws -> EditorImageAssetContentProof {
        let proof = try EditorImageDirectoryLineage.withTransientDirectoryChain(
            rootAuthority: rootAuthority, components: parentLineage.components,
            body: { directory in
                let raw = openEditorImageAssetLeaf(directoryDescriptor: directory, leafName: leafName)
                guard raw >= 0 else { throw editorImagePOSIXError() }
                defer { Darwin.close(raw) }
                let metadata = try editorImageAssetStableMetadata(descriptor: raw)
                try validateEditorImageByteCount(metadata.byteCount, filename: leafName)
                return try editorImageAssetContentProof(descriptor: raw)
            }
        )
        guard proof.identity == identity else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        return proof
    }

    func hasSameRetainedParentLineage(as other: EditorImageAssetDocumentAuthority) -> Bool {
        parentLineage.hasSameLineage(as: other.parentLineage)
    }

    /// Rebinds an atomic-save replacement. The path is walked again from the root, and every folder on it must
    /// still have the recorded identity, so a replacement parent cannot acquire authority.
    func rebindDocument(expectedIdentity: WorkspaceFileSystemIdentity) throws -> EditorImageAssetDocumentAuthority {
        let rebound = try EditorImageAssetDocumentAuthority(location: location, expectedIdentity: expectedIdentity)
        guard hasSameRetainedParentLineage(as: rebound) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return rebound
    }
}

// swiftlint:disable:next type_name
struct PreparedEditorImageAssetDocumentAuthority: @unchecked Sendable {
    let location: WorkspaceFileSystemLocation
    let identity: WorkspaceFileSystemIdentity
    let authority: EditorImageAssetDocumentAuthority

    func matches(
        location candidateLocation: WorkspaceFileSystemLocation,
        identity candidateIdentity: WorkspaceFileSystemIdentity
    ) -> Bool {
        location == candidateLocation && identity == candidateIdentity
    }

    func validateLoadedIdentityAndNamespace(_ loadedIdentity: WorkspaceFileSystemIdentity) throws {
        guard loadedIdentity == identity else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        try authority.validateNamespaceBinding()
    }
}

// swiftlint:disable:next type_name
struct RetainedEditorImageAssetDocumentAuthority {
    let location: WorkspaceFileSystemLocation
    let identity: WorkspaceFileSystemIdentity
    let authority: EditorImageAssetDocumentAuthority

    init(_ prepared: PreparedEditorImageAssetDocumentAuthority) {
        location = prepared.location
        identity = prepared.identity
        authority = prepared.authority
    }

    func matches(
        location candidateLocation: WorkspaceFileSystemLocation,
        identity candidateIdentity: WorkspaceFileSystemIdentity
    ) -> Bool {
        location == candidateLocation && identity == candidateIdentity
    }
}

struct PreparedEditorImageAssetDocumentRead: @unchecked Sendable {
    let result: MarkdownFileReadResult
    let preparedAuthority: PreparedEditorImageAssetDocumentAuthority
}

/// A destination parent captured before a Save Copy writer enters the mutable namespace.
/// No descriptor stays open. A durable result can acquire its new leaf only while every folder on the path still
/// has the identity recorded here.
struct PreparedImageAssetDestinationAuthority: @unchecked Sendable {
    let location: WorkspaceFileSystemLocation
    private let parentLineage: EditorImageDirectoryLineage
    private let leafName: String

    fileprivate init(
        location: WorkspaceFileSystemLocation,
        parentLineage: EditorImageDirectoryLineage,
        leafName: String
    ) {
        self.location = location
        self.parentLineage = parentLineage
        self.leafName = leafName
    }

    func validateParentNamespaceBinding() throws {
        try SecurityScopedAccess
            .withAccess(to: location.securityScopedURL) { try parentLineage.validateNamespaceBinding() }
    }

    func bindWrittenDocument(expectedIdentity: WorkspaceFileSystemIdentity) throws
        -> PreparedEditorImageAssetDocumentAuthority
    {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            try parentLineage.validateNamespaceBinding()
            let authority = try EditorImageAssetDocumentAuthority(
                location: location,
                expectedIdentity: expectedIdentity
            )
            guard parentLineage.hasSameLineage(as: authority.parentLineage) else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            return PreparedEditorImageAssetDocumentAuthority(
                location: location, identity: expectedIdentity, authority: authority
            )
        }
    }
}

func prepareEditorImageAssetDocumentDestinationAuthority(
    at location: WorkspaceFileSystemLocation
) throws -> PreparedImageAssetDestinationAuthority {
    try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
        let components = location.relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let leafName = components.last else { throw WorkspaceAnchoredFileSystemError.missing }
        let lineage = try EditorImageDirectoryLineage.capture(
            rootAuthority: location.rootAuthority, components: Array(components.dropLast())
        )
        return PreparedImageAssetDestinationAuthority(location: location, parentLineage: lineage, leafName: leafName)
    }
}

func prepareEditorImageAssetDocumentAuthority(
    at location: WorkspaceFileSystemLocation, expecting expectedIdentity: WorkspaceFileSystemIdentity? = nil
) throws -> PreparedEditorImageAssetDocumentAuthority {
    try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
        let authority = try EditorImageAssetDocumentAuthority(location: location, expectedIdentity: expectedIdentity)
        return PreparedEditorImageAssetDocumentAuthority(
            location: location, identity: authority.identity, authority: authority
        )
    }
}

/// Records the identities of the parent folders and the file before loading, requires the coherent load to use
/// the recorded file, and finally proves that the path still names the same folders and file.
func prepareEditorImageAssetDocumentRead(
    fileStore: MarkdownFileStore, at location: WorkspaceFileSystemLocation,
    expecting expectedIdentity: WorkspaceFileSystemIdentity? = nil
) throws -> PreparedEditorImageAssetDocumentRead {
    try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
        let preparedAuthority = try prepareEditorImageAssetDocumentAuthority(at: location, expecting: expectedIdentity)
        let result = try fileStore.load(at: location, expecting: preparedAuthority.identity)
        try preparedAuthority.validateLoadedIdentityAndNamespace(result.metadata.identity)
        return PreparedEditorImageAssetDocumentRead(result: result, preparedAuthority: preparedAuthority)
    }
}
