import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

enum EditorImagePasteError: LocalizedError {
    case cannotConvertTIFF
    case documentChanged

    var errorDescription: String? {
        switch self {
        case .cannotConvertTIFF:
            "The TIFF image on the clipboard could not be converted to PNG."
        case .documentChanged:
            "The document changed while preparing the image. Paste again at the current selection."
        }
    }
}

enum EditorImageAssetDiscardEvent: Equatable {
    case willRename(originalLeafName: String)
}

typealias EditorImageAssetDiscardEventHandler = @Sendable (EditorImageAssetDiscardEvent) throws -> Void

struct EditorImageAssetDiscardOutcome {
    var didChangeWorkspace = false
    var issues: [String] = []

    var userFacingIssue: EditorImageAssetDiscardIssue? {
        issues.isEmpty ? nil : EditorImageAssetDiscardIssue(details: issues)
    }
}

struct EditorImageAssetDiscardIssue: LocalizedError {
    let details: [String]

    var errorDescription: String? {
        "Plainsong preserved image data because it changed or could not be safely removed: " +
            details.joined(separator: "; ")
    }
}

struct EditorImageAssetPlacement {
    let relativePaths: [String]
    let createdAssets: [CreatedEditorImageAsset]
    let documentAuthority: EditorImageAssetDocumentAuthority
    let retainedReferences: [RetainedEditorImageAssetReference]
}

struct RetainedEditorImageAssetReference {
    let authority: EditorImageAssetDocumentAuthority
    let proof: WorkspaceAnchoredImageProof
}

final class CreatedEditorImageAsset: @unchecked Sendable {
    let published: WorkspacePublishedImageAsset
    let directoryLineage: EditorImageDirectoryLineage
    private let lock = NSLock()
    private var isDiscardClaimed = false

    init(published: WorkspacePublishedImageAsset, directoryLineage: EditorImageDirectoryLineage) {
        self.published = published
        self.directoryLineage = directoryLineage
    }

    var fileURL: URL { published.location.fileURL }
    var leafName: String { published.location.fileURL.lastPathComponent }

    func claimDiscard() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isDiscardClaimed else { return false }
        isDiscardClaimed = true
        return true
    }
}

struct EditorImageAssetPlacementRollbackError: LocalizedError {
    let originalDescription: String
    let cleanupDescriptions: [String]
    let didChangeWorkspace: Bool

    init(wrapping error: Error, cleanupDescriptions: [String], didChangeWorkspace: Bool) {
        if let prior = error as? EditorImageAssetPlacementRollbackError {
            originalDescription = prior.originalDescription
            self.cleanupDescriptions = prior.cleanupDescriptions + cleanupDescriptions
            self.didChangeWorkspace = prior.didChangeWorkspace
                || didChangeWorkspace
                || !self.cleanupDescriptions.isEmpty
        } else {
            originalDescription = error.localizedDescription
            self.cleanupDescriptions = cleanupDescriptions
            self.didChangeWorkspace = didChangeWorkspace || !cleanupDescriptions.isEmpty
        }
    }

    var needsPropagation: Bool { didChangeWorkspace || !cleanupDescriptions.isEmpty }

    var errorDescription: String? {
        guard !cleanupDescriptions.isEmpty else { return originalDescription }
        return "\(originalDescription) Cleanup also needs attention: " +
            cleanupDescriptions.joined(separator: "; ")
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset],
    assetFolderRelativePath: String,
    rootURL: URL,
    currentFileURL: URL,
    rootAuthority capturedRootAuthority: WorkspaceFileSystemRootAuthority? = nil
) throws -> EditorImageAssetPlacement {
    let securityScopedURL = capturedRootAuthority?.securityScopedURL ?? rootURL
    return try SecurityScopedAccess.withAccess(to: securityScopedURL) {
        let rootAuthority = try capturedRootAuthority ?? WorkspaceFileSystemRootAuthority(
            rootURL: rootURL,
            securityScopedURL: securityScopedURL
        )
        try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: rootURL)
        let currentLocation = try rootAuthority.canonicalizedLocation(forFileURL: currentFileURL)
        let documentAuthority = try EditorImageAssetDocumentAuthority(location: currentLocation)
        return try placeEditorImageAssets(
            assets: assets,
            assetFolderRelativePath: assetFolderRelativePath,
            documentAuthority: documentAuthority,
            managesSecurityScope: false
        )
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset],
    assetFolderRelativePath: String,
    documentAuthority: EditorImageAssetDocumentAuthority,
    managesSecurityScope: Bool = true
) throws -> EditorImageAssetPlacement {
    let run = {
        try documentAuthority.validateNamespaceBinding()
        let folderComponents = try editorImageAssetFolderComponents(assetFolderRelativePath)
        let targetDirComponents = documentAuthority.currentDirectoryComponents + folderComponents
        let targetDirRelativePath = targetDirComponents.joined(separator: "/")

        var relativePaths: [String] = []
        var createdAssets: [CreatedEditorImageAsset] = []
        var retainedReferences: [RetainedEditorImageAssetReference] = []

        do {
            for asset in assets {
                try documentAuthority.validateNamespaceBinding()
                switch asset {
                case let .tiff(data, _):
                    let png = try editorImagePNG(fromTIFF: data)
                    let created = try publishCreatedImage(
                        png,
                        suggestedFilename: "image.png",
                        targetDirComponents: targetDirComponents,
                        targetDirRelativePath: targetDirRelativePath,
                        rootAuthority: documentAuthority.rootAuthority
                    )
                    createdAssets.append(created)
                    relativePaths.append(editorImageRelativePath(
                        from: documentAuthority.currentDirectoryComponents,
                        to: targetDirComponents + [created.leafName]
                    ))
                case let .data(data, suggestedFilename):
                    let created = try publishCreatedImage(
                        data,
                        suggestedFilename: suggestedFilename,
                        targetDirComponents: targetDirComponents,
                        targetDirRelativePath: targetDirRelativePath,
                        rootAuthority: documentAuthority.rootAuthority
                    )
                    createdAssets.append(created)
                    relativePaths.append(editorImageRelativePath(
                        from: documentAuthority.currentDirectoryComponents,
                        to: targetDirComponents + [created.leafName]
                    ))
                case let .file(sourceURL):
                    try placeFileImage(
                        sourceURL,
                        documentAuthority: documentAuthority,
                        targetDirComponents: targetDirComponents,
                        targetDirRelativePath: targetDirRelativePath,
                        relativePaths: &relativePaths,
                        createdAssets: &createdAssets,
                        retainedReferences: &retainedReferences
                    )
                }
                try documentAuthority.validateNamespaceBinding()
            }
        } catch {
            let outcome = discardEditorImageAssets(
                createdAssets,
                rootURL: documentAuthority.location.securityScopedURL
            )
            let rollbackError = EditorImageAssetPlacementRollbackError(
                wrapping: error,
                cleanupDescriptions: outcome.issues,
                didChangeWorkspace: outcome.didChangeWorkspace
            )
            if rollbackError.needsPropagation { throw rollbackError }
            throw error
        }

        return EditorImageAssetPlacement(
            relativePaths: relativePaths,
            createdAssets: createdAssets,
            documentAuthority: documentAuthority,
            retainedReferences: retainedReferences
        )
    }

    if managesSecurityScope {
        return try SecurityScopedAccess.withAccess(to: documentAuthority.location.securityScopedURL, run)
    }
    return try run()
}

func validateEditorImageAssetPlacementForCommit(_ placement: EditorImageAssetPlacement) throws {
    try placement.documentAuthority.validateNamespaceBinding()
    for created in placement.createdAssets {
        try created.directoryLineage.validateNamespaceBinding()
        let current = try WorkspaceAnchoredImageWriter.readProof(at: created.published.location)
        guard current == created.published.proof else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
    for reference in placement.retainedReferences {
        try reference.authority.validateNamespaceBinding()
        let current = try WorkspaceAnchoredImageWriter.readProof(at: reference.authority.location)
        guard current == reference.proof else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
}

func discardEditorImageAssets(
    _ assets: [CreatedEditorImageAsset],
    rootURL: URL,
    eventHandler: EditorImageAssetDiscardEventHandler? = nil
) -> EditorImageAssetDiscardOutcome {
    SecurityScopedAccess.withAccess(to: rootURL) {
        var outcome = EditorImageAssetDiscardOutcome()
        for asset in assets {
            guard asset.claimDiscard() else { continue }
            if let eventHandler {
                do {
                    try eventHandler(.willRename(originalLeafName: asset.leafName))
                } catch {
                    outcome.issues.append(
                        "asset preserved at \(asset.fileURL.path(percentEncoded: false)) (\(error.localizedDescription))"
                    )
                    continue
                }
            }
            switch WorkspaceAnchoredImageWriter.rollback(asset.published) {
            case .removed:
                outcome.didChangeWorkspace = true
            case .alreadyMissing:
                continue
            case .retainedDifferentEntry:
                outcome.issues.append(
                    "asset preserved at \(asset.fileURL.path(percentEncoded: false)) (entry changed after placement)"
                )
            case let .indeterminate(reason):
                outcome.issues.append(
                    "asset preserved at \(asset.fileURL.path(percentEncoded: false)) (\(reason))"
                )
            }
        }
        return outcome
    }
}

private func placeFileImage(
    _ sourceURL: URL,
    documentAuthority: EditorImageAssetDocumentAuthority,
    targetDirComponents: [String],
    targetDirRelativePath: String,
    relativePaths: inout [String],
    createdAssets: inout [CreatedEditorImageAsset],
    retainedReferences: inout [RetainedEditorImageAssetReference]
) throws {
    try SecurityScopedAccess.withAccess(to: sourceURL) {
        if let sourceLocation = try? documentAuthority.rootAuthority.canonicalizedLocation(forFileURL: sourceURL) {
            try validateEditorImageFilename(sourceLocation.fileURL.lastPathComponent)
            let sourceAuthority = try EditorImageAssetDocumentAuthority(location: sourceLocation)
            let proof = try WorkspaceAnchoredImageWriter.readProof(at: sourceLocation)
            guard proof.identity == sourceAuthority.identity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            try documentAuthority.validateNamespaceBinding()
            try sourceAuthority.validateNamespaceBinding()
            retainedReferences.append(RetainedEditorImageAssetReference(authority: sourceAuthority, proof: proof))
            relativePaths.append(editorImageRelativePath(
                from: documentAuthority.currentDirectoryComponents,
                to: sourceLocation.relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            ))
        } else {
            let importedData = try readExternalImageFile(at: sourceURL)
            let created = try publishCreatedImage(
                importedData,
                suggestedFilename: sourceURL.lastPathComponent,
                targetDirComponents: targetDirComponents,
                targetDirRelativePath: targetDirRelativePath,
                rootAuthority: documentAuthority.rootAuthority
            )
            createdAssets.append(created)
            relativePaths.append(editorImageRelativePath(
                from: documentAuthority.currentDirectoryComponents,
                to: targetDirComponents + [created.leafName]
            ))
        }
    }
}

private func publishCreatedImage(
    _ data: Data,
    suggestedFilename: String,
    targetDirComponents: [String],
    targetDirRelativePath: String,
    rootAuthority: WorkspaceFileSystemRootAuthority
) throws -> CreatedEditorImageAsset {
    try validateEditorImageFilename(suggestedFilename)
    guard Int64(data.count) <= MarkdownImageAssetPolicy.maximumFileSizeBytes else {
        throw WorkspaceImageAssetStoreError.importedImageTooLarge(
            suggestedFilename,
            maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
        )
    }
    let published = try WorkspaceAnchoredImageWriter.publish(
        data: data,
        preferredFilename: suggestedFilename,
        inDirectory: targetDirRelativePath,
        under: rootAuthority,
        allowUniqueSuffix: true,
        maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
    )
    do {
        let lineage = try EditorImageDirectoryLineage.capture(
            rootAuthority: rootAuthority,
            components: targetDirComponents
        )
        return CreatedEditorImageAsset(published: published, directoryLineage: lineage)
    } catch {
        _ = WorkspaceAnchoredImageWriter.rollback(published)
        throw error
    }
}
