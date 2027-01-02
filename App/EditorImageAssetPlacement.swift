import Darwin
import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct EditorImageAssetPlacement {
    let relativePaths: [String]
    let createdAssets: [CreatedEditorImageAsset]
    let documentAuthority: EditorImageAssetDocumentAuthority
    let retainedReferences: [RetainedEditorImageAssetReference]
}

enum EditorImageAssetPlacementEvent: Equatable {
    case willPublish(URL), didRenameBeforeValidation(URL), didPublish(URL), didCaptureWorkspaceReference(URL)
}

typealias EditorImageAssetPlacementEventHandler = @Sendable (EditorImageAssetPlacementEvent) throws -> Void

struct RetainedEditorImageAssetReference {
    let authority: EditorImageAssetDocumentAuthority
    let proof: EditorImageAssetContentProof
}

/// Holds the asset folder open while an insertion is in flight, so publishing and cleanup keep
/// acting on that folder if its path moves. Only created assets own one: a document's own
/// authority stays free of descriptors.
final class EditorImageAssetDirectoryLease: Sendable {
    let directoryURL: URL
    private let lineage: EditorImageDirectoryLineage
    private let directory: EditorImageDescriptor

    var descriptor: Int32 {
        directory.rawValue
    }

    var rootAuthority: WorkspaceFileSystemRootAuthority {
        lineage.rootAuthority
    }

    /// Creates the folders missing below the document's own folder.
    init(document: EditorImageAssetDocumentAuthority, assetFolderComponents: [String]) throws {
        try document.validateNamespaceBinding()
        let root = document.rootAuthority
        let parents = document.parentLineage
        let components = parents.components + assetFolderComponents
        func openDirectory(_ path: String, in parent: EditorImageDescriptor? = nil) -> Int32 {
            parent.map { openEditorImageAssetDirectory(parentDescriptor: $0.rawValue, path: path) }
                ?? openEditorImageAssetDirectory(path: path, noFollowAny: true)
        }
        var raw = openDirectory(root.canonicalRootURL.path(percentEncoded: false))
        guard raw >= 0 else { throw editorImagePOSIXError() }
        var current = EditorImageDescriptor(raw)
        var identities = try [EditorImageDirectoryLineage.directoryIdentity(descriptor: raw)]
        for (index, component) in components.enumerated() {
            raw = openDirectory(component, in: current)
            if raw < 0, errno == ENOENT, index >= parents.components.count {
                let created = component.withCString { Darwin.mkdirat(current.rawValue, $0, 0o755) }
                guard created == 0 || errno == EEXIST else { throw editorImagePOSIXError() }
                raw = openDirectory(component, in: current)
            }
            guard raw >= 0 else { throw editorImagePOSIXError() }
            current = EditorImageDescriptor(raw)
            try identities.append(EditorImageDirectoryLineage.directoryIdentity(descriptor: raw))
        }
        guard identities.starts(with: parents.identities) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        directory = current
        lineage = EditorImageDirectoryLineage(rootAuthority: root, components: components, identities: identities)
        directoryURL = components.reduce(root.canonicalRootURL) { $0.appendingPathComponent($1, isDirectory: true) }
        try validateNamespaceBinding()
    }

    func validateNamespaceBinding() throws {
        try lineage.validateNamespaceBinding()
    }
}

final class CreatedEditorImageAsset: @unchecked Sendable {
    let directory: EditorImageAssetDirectoryLease
    let leafName: String
    let proof: EditorImageAssetContentProof
    private let file: EditorImageDescriptor
    private let lock = NSLock()
    private var isDiscardClaimed = false

    init(
        directory: EditorImageAssetDirectoryLease, file: EditorImageDescriptor, leafName: String,
        proof: EditorImageAssetContentProof
    ) {
        self.directory = directory
        self.file = file
        self.leafName = leafName
        self.proof = proof
    }

    var descriptor: Int32 {
        file.rawValue
    }

    var fileURL: URL {
        directory.directoryURL.appendingPathComponent(leafName, isDirectory: false)
    }

    func claimDiscard() -> Bool {
        lock.withLock {
            guard !isDiscardClaimed else { return false }
            isDiscardClaimed = true
            return true
        }
    }

    func validateNamespaceBinding() throws {
        try directory.validateNamespaceBinding()
        try validateEditorImageNamespaceEntry(
            directoryDescriptor: directory.descriptor, leafName: leafName, expectedIdentity: proof.identity
        )
    }
}

struct EditorImageAssetPlacementRollbackError: LocalizedError {
    let originalDescription: String
    let cleanupDescriptions: [String]
    let didChangeWorkspace: Bool

    init(wrapping error: Error, cleanupDescriptions: [String], didChangeWorkspace: Bool) {
        let prior = error as? Self
        originalDescription = prior?.originalDescription ?? error.localizedDescription
        self.cleanupDescriptions = (prior?.cleanupDescriptions ?? []) + cleanupDescriptions
        self.didChangeWorkspace = prior?.didChangeWorkspace == true || didChangeWorkspace
            || !self.cleanupDescriptions.isEmpty
    }

    var errorDescription: String? {
        cleanupDescriptions.isEmpty
            ? originalDescription
            : "\(originalDescription) Cleanup also needs attention: \(cleanupDescriptions.joined(separator: "; "))"
    }

    /// `nil` when cleanup neither changed the workspace nor left anything to report, so the
    /// original error says it all.
    var errorToThrow: Error? {
        didChangeWorkspace ? self : nil
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset], assetFolderRelativePath: String, rootURL: URL, currentFileURL: URL,
    rootAuthority capturedRootAuthority: WorkspaceFileSystemRootAuthority? = nil,
    eventHandler: EditorImageAssetPlacementEventHandler? = nil
) throws -> EditorImageAssetPlacement {
    let scopedURL = capturedRootAuthority?.securityScopedURL ?? rootURL
    return try SecurityScopedAccess.withAccess(to: scopedURL) {
        let rootAuthority = try capturedRootAuthority
            ?? WorkspaceFileSystemRootAuthority(rootURL: rootURL, securityScopedURL: scopedURL)
        try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: rootURL)
        let currentLocation = try rootAuthority.canonicalizedLocation(forFileURL: currentFileURL)
        return try placeEditorImageAssets(
            assets: assets, assetFolderRelativePath: assetFolderRelativePath,
            documentAuthority: EditorImageAssetDocumentAuthority(location: currentLocation),
            eventHandler: eventHandler, managesSecurityScope: false
        )
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset], assetFolderRelativePath: String,
    documentAuthority: EditorImageAssetDocumentAuthority,
    eventHandler: EditorImageAssetPlacementEventHandler? = nil, managesSecurityScope: Bool = true
) throws -> EditorImageAssetPlacement {
    let scopedURL = documentAuthority.location.securityScopedURL
    guard !managesSecurityScope else {
        return try SecurityScopedAccess.withAccess(to: scopedURL) {
            try placeEditorImageAssets(
                assets: assets, assetFolderRelativePath: assetFolderRelativePath,
                documentAuthority: documentAuthority, eventHandler: eventHandler, managesSecurityScope: false
            )
        }
    }
    try documentAuthority.validateNamespaceBinding()
    var placer = try EditorImageAssetPlacer(
        document: documentAuthority, folderComponents: editorImageAssetFolderComponents(assetFolderRelativePath),
        eventHandler: eventHandler
    )
    do {
        for asset in assets {
            try documentAuthority.validateNamespaceBinding()
            try placer.append(asset)
            try documentAuthority.validateNamespaceBinding()
        }
    } catch {
        let outcome = discardEditorImageAssets(placer.createdAssets, rootURL: scopedURL)
        throw EditorImageAssetPlacementRollbackError(
            wrapping: error, cleanupDescriptions: outcome.issues, didChangeWorkspace: outcome.didChangeWorkspace
        ).errorToThrow ?? error
    }
    return EditorImageAssetPlacement(
        relativePaths: placer.relativePaths, createdAssets: placer.createdAssets,
        documentAuthority: documentAuthority, retainedReferences: placer.retainedReferences
    )
}

private struct EditorImageAssetPlacer {
    let document: EditorImageAssetDocumentAuthority
    let folderComponents: [String]
    let eventHandler: EditorImageAssetPlacementEventHandler?
    var relativePaths: [String] = []
    var createdAssets: [CreatedEditorImageAsset] = []
    var retainedReferences: [RetainedEditorImageAssetReference] = []
    var assetDirectory: EditorImageAssetDirectoryLease?

    mutating func append(_ asset: EditorImageAsset) throws {
        switch asset {
        case let .tiff(data, _): try create(editorImagePNG(fromTIFF: data), suggestedFilename: "image.png")
        case let .data(data, suggestedFilename): try create(data, suggestedFilename: suggestedFilename)
        case let .file(sourceURL):
            // Keep the supplied spelling. Resolving symlinks can turn `/private/var` back into the
            // `/var` symlink, which loses workspace containment and fails the no-follow open.
            try SecurityScopedAccess.withAccess(to: sourceURL) {
                if let location = try? document.rootAuthority.canonicalizedLocation(forFileURL: sourceURL) {
                    try reference(location)
                } else {
                    try create(readEditorImageFile(at: sourceURL), suggestedFilename: sourceURL.lastPathComponent)
                }
            }
        }
    }

    private mutating func reference(_ location: WorkspaceFileSystemLocation) throws {
        let authority = try EditorImageAssetDocumentAuthority(location: location)
        try eventHandler?(.didCaptureWorkspaceReference(location.fileURL))
        try validateEditorImageFilename(authority.leafName)
        // The parent chain is checked on both sides of the read, so no other bytes get authorized.
        try authority.validateNamespaceBinding()
        let proof = try authority.contentProof()
        try document.validateNamespaceBinding()
        try authority.validateNamespaceBinding()
        retainedReferences.append(.init(authority: authority, proof: proof))
        relativePaths.append(editorImageRelativePath(
            from: document.currentDirectoryComponents,
            to: authority.currentDirectoryComponents + [authority.leafName]
        ))
    }

    private mutating func create(_ data: Data, suggestedFilename: String) throws {
        try validateEditorImageFilename(suggestedFilename)
        try validateEditorImageByteCount(Int64(data.count), filename: suggestedFilename)
        let directory = try assetDirectory
            ?? EditorImageAssetDirectoryLease(document: document, assetFolderComponents: folderComponents)
        assetDirectory = directory
        let created = try publish(
            data, filename: URL(fileURLWithPath: suggestedFilename).lastPathComponent, in: directory
        )
        createdAssets.append(created)
        try eventHandler?(.didPublish(created.fileURL))
        try document.validateNamespaceBinding()
        try directory.validateNamespaceBinding()
        relativePaths.append((folderComponents + [created.leafName]).joined(separator: "/"))
    }

    /// Writes a hidden staging file, then renames it to the first free name without replacing
    /// anything. A failure moves whatever was written to a visible recovery name.
    private func publish(
        _ data: Data, filename: String, in directory: EditorImageAssetDirectoryLease
    ) throws -> CreatedEditorImageAsset {
        try document.validateNamespaceBinding()
        try directory.validateNamespaceBinding()
        let stagingName = ".plainsong-image-stage-\(UUID().uuidString)"
        let raw = stagingName.withCString {
            Darwin.openat(directory.descriptor, $0, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard raw >= 0 else { throw editorImagePOSIXError() }
        let file = EditorImageDescriptor(raw)
        func asset(named leafName: String, _ proof: EditorImageAssetContentProof) -> CreatedEditorImageAsset {
            CreatedEditorImageAsset(directory: directory, file: file, leafName: leafName, proof: proof)
        }
        var written: CreatedEditorImageAsset?
        do {
            try writeEditorImageData(data, to: raw)
            guard Darwin.fchmod(raw, 0o644) == 0, Darwin.fsync(raw) == 0 else { throw editorImagePOSIXError() }
            let proof = try editorImageAssetContentProof(descriptor: raw)
            let staged = asset(named: stagingName, proof)
            written = staged
            for index in 0 ..< Int.max {
                let published = asset(named: uniqueEditorImageFilename(filename, index: index), proof)
                try eventHandler?(.willPublish(published.fileURL))
                try validate(staged)
                guard secureEditorImageRename(
                    parentDescriptor: directory.descriptor, from: stagingName, to: published.leafName
                ) == 0 else {
                    if errno == EEXIST { continue }
                    throw editorImagePOSIXError()
                }
                written = published
                try eventHandler?(.didRenameBeforeValidation(published.fileURL))
                try validate(published)
                return published
            }
            throw WorkspaceImageAssetStoreError.couldNotCreateAssetFile(filename)
        } catch {
            if written == nil, let proof = try? editorImageAssetContentProof(descriptor: raw) {
                written = asset(named: stagingName, proof)
            }
            let disposition = written.map { EditorImageAssetDiscard(asset: $0).run() } ?? .init(artifacts: [.init(
                location: editorImageAssetPreservedLocation(descriptor: raw, leafNameHint: stagingName),
                reason: "could not establish stable staging content proof", isRecovery: false
            )])
            let description = disposition.artifacts.map { $0.description(of: "staging file") }.joined(separator: "; ")
            throw EditorImageAssetPlacementRollbackError(
                wrapping: error, cleanupDescriptions: description.isEmpty ? [] : [description],
                didChangeWorkspace: disposition.didChangeWorkspace
            ).errorToThrow ?? error
        }
    }

    private func validate(_ asset: CreatedEditorImageAsset) throws {
        try validateEditorImageNamespaceEntry(
            directoryDescriptor: asset.directory.descriptor, leafName: asset.leafName,
            expectedIdentity: asset.proof.identity
        )
        guard try editorImageAssetContentProof(descriptor: asset.descriptor) == asset.proof else {
            throw CocoaError(.fileReadUnknown)
        }
        try document.validateNamespaceBinding()
        try asset.directory.validateNamespaceBinding()
    }
}

func validateEditorImageAssetPlacementForCommit(_ placement: EditorImageAssetPlacement) throws {
    func validateNamespace() throws {
        try placement.documentAuthority.validateNamespaceBinding()
        for reference in placement.retainedReferences {
            try reference.authority.validateNamespaceBinding()
        }
        for asset in placement.createdAssets {
            try asset.validateNamespaceBinding()
        }
    }
    try validateNamespace()
    for reference in placement.retainedReferences {
        guard try reference.authority.contentProof() == reference.proof else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
    }
    for asset in placement.createdAssets {
        guard try editorImageAssetContentProof(descriptor: asset.descriptor) == asset.proof else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
    }
    // Hashing takes time in which a name can move, so the last check before EditorKit edits the
    // Markdown reads names only.
    try validateNamespace()
}
