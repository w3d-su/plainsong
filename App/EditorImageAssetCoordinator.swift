import AppKit
import Darwin
import EditorKit
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

enum EditorImagePasteError: LocalizedError {
    case cannotConvertTIFF, documentChanged

    var errorDescription: String? {
        switch self {
        case .cannotConvertTIFF: "The TIFF image on the clipboard could not be converted to PNG."
        case .documentChanged: "The document changed while preparing the image. Paste again at the current selection."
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
        "Plainsong preserved image data because it changed or could not be safely removed: "
            + details.joined(separator: "; ")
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

    var fileURL: URL {
        published.location.fileURL
    }

    var leafName: String {
        published.location.fileURL.lastPathComponent
    }

    func claimDiscard() -> Bool {
        lock.withLock {
            guard !isDiscardClaimed else { return false }
            isDiscardClaimed = true
            return true
        }
    }
}

struct EditorImageAssetPlacementRollbackError: LocalizedError {
    let originalDescription: String
    let cleanupDescriptions: [String]
    let didChangeWorkspace: Bool

    init(wrapping error: Error, cleanupDescriptions: [String], didChangeWorkspace: Bool) {
        if let prior = error as? Self {
            originalDescription = prior.originalDescription
            self.cleanupDescriptions = prior.cleanupDescriptions + cleanupDescriptions
            self.didChangeWorkspace = prior.didChangeWorkspace || didChangeWorkspace || !self.cleanupDescriptions
                .isEmpty
        } else {
            originalDescription = error.localizedDescription
            self.cleanupDescriptions = cleanupDescriptions
            self.didChangeWorkspace = didChangeWorkspace || !cleanupDescriptions.isEmpty
        }
    }

    var needsPropagation: Bool {
        didChangeWorkspace || !cleanupDescriptions.isEmpty
    }

    var errorDescription: String? {
        cleanupDescriptions.isEmpty
            ? originalDescription
            : "\(originalDescription) Cleanup also needs attention: \(cleanupDescriptions.joined(separator: "; "))"
    }
}

enum WorkspaceImageThumbnailRefreshPaths {
    static func changedRasterPaths(
        from previousSnapshot: WorkspaceFileSnapshot, to currentSnapshot: WorkspaceFileSnapshot
    ) -> [String] {
        let prev = Dictionary(uniqueKeysWithValues: previousSnapshot.entries.map { ($0.relativePath, $0) })
        let curr = Dictionary(uniqueKeysWithValues: currentSnapshot.entries.map { ($0.relativePath, $0) })
        return Set(prev.keys).union(curr.keys).filter { path in
            prev[path] != curr[path]
                && MarkdownImageAssetPolicy.isAllowedPathExtension((path as NSString).pathExtension)
                && (prev[path]?.kind == .image || curr[path]?.kind == .image)
        }.sorted()
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset], assetFolderRelativePath: String, rootURL: URL, currentFileURL: URL,
    rootAuthority capturedRootAuthority: WorkspaceFileSystemRootAuthority? = nil
) throws -> EditorImageAssetPlacement {
    let scopedURL = capturedRootAuthority?.securityScopedURL ?? rootURL
    return try SecurityScopedAccess.withAccess(to: scopedURL) {
        let rootAuthority = try capturedRootAuthority
            ?? WorkspaceFileSystemRootAuthority(rootURL: rootURL, securityScopedURL: scopedURL)
        try rootAuthority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: rootURL)
        let currentLocation = try rootAuthority.canonicalizedLocation(forFileURL: currentFileURL)
        let documentAuthority = try EditorImageAssetDocumentAuthority(location: currentLocation)
        return try placeEditorImageAssets(
            assets: assets, assetFolderRelativePath: assetFolderRelativePath,
            documentAuthority: documentAuthority, managesSecurityScope: false
        )
    }
}

// swiftlint:disable:next function_body_length
func placeEditorImageAssets(
    assets: [EditorImageAsset], assetFolderRelativePath: String,
    documentAuthority: EditorImageAssetDocumentAuthority, managesSecurityScope: Bool = true
) throws -> EditorImageAssetPlacement {
    let run = {
        try documentAuthority.validateNamespaceBinding()
        let targetDirComponents = try documentAuthority.currentDirectoryComponents
            + editorImageAssetFolderComponents(assetFolderRelativePath)
        let targetDirRelativePath = targetDirComponents.joined(separator: "/")
        var relativePaths: [String] = []
        var createdAssets: [CreatedEditorImageAsset] = []
        var retainedReferences: [RetainedEditorImageAssetReference] = []

        func appendCreated(_ data: Data, suggestedFilename: String) throws {
            let created = try publishCreatedImage(
                data, suggestedFilename: suggestedFilename, targetDirComponents: targetDirComponents,
                targetDirRelativePath: targetDirRelativePath, rootAuthority: documentAuthority.rootAuthority
            )
            createdAssets.append(created)
            relativePaths.append(editorImageRelativePath(
                from: documentAuthority.currentDirectoryComponents, to: targetDirComponents + [created.leafName]
            ))
        }

        do {
            for asset in assets {
                try documentAuthority.validateNamespaceBinding()
                switch asset {
                case let .tiff(data, _):
                    try appendCreated(editorImagePNG(fromTIFF: data), suggestedFilename: "image.png")
                case let .data(data, suggestedFilename):
                    try appendCreated(data, suggestedFilename: suggestedFilename)
                case let .file(sourceURL):
                    try SecurityScopedAccess.withAccess(to: sourceURL) {
                        if let loc = try? documentAuthority.rootAuthority.canonicalizedLocation(forFileURL: sourceURL) {
                            try validateEditorImageFilename(loc.fileURL.lastPathComponent)
                            let sourceAuthority = try EditorImageAssetDocumentAuthority(location: loc)
                            let proof = try WorkspaceAnchoredImageWriter.readProof(at: loc)
                            guard proof.identity == sourceAuthority.identity else {
                                throw WorkspaceAnchoredFileSystemError.namespaceChanged
                            }
                            try documentAuthority.validateNamespaceBinding()
                            try sourceAuthority.validateNamespaceBinding()
                            retainedReferences.append(.init(authority: sourceAuthority, proof: proof))
                            let components = loc.relativePath.split(separator: "/", omittingEmptySubsequences: true)
                                .map(String.init)
                            relativePaths.append(editorImageRelativePath(
                                from: documentAuthority.currentDirectoryComponents, to: components
                            ))
                        } else {
                            try appendCreated(
                                readExternalImageFile(at: sourceURL), suggestedFilename: sourceURL.lastPathComponent
                            )
                        }
                    }
                }
                try documentAuthority.validateNamespaceBinding()
            }
        } catch {
            let outcome = discardEditorImageAssets(createdAssets, rootURL: documentAuthority.location.securityScopedURL)
            let rollbackError = EditorImageAssetPlacementRollbackError(
                wrapping: error, cleanupDescriptions: outcome.issues, didChangeWorkspace: outcome.didChangeWorkspace
            )
            if rollbackError.needsPropagation { throw rollbackError }
            throw error
        }
        return EditorImageAssetPlacement(
            relativePaths: relativePaths, createdAssets: createdAssets,
            documentAuthority: documentAuthority, retainedReferences: retainedReferences
        )
    }
    return managesSecurityScope
        ? try SecurityScopedAccess.withAccess(to: documentAuthority.location.securityScopedURL, run)
        : try run()
}

func validateEditorImageAssetPlacementForCommit(_ placement: EditorImageAssetPlacement) throws {
    try placement.documentAuthority.validateNamespaceBinding()
    for created in placement.createdAssets {
        try created.directoryLineage.validateNamespaceBinding()
        guard try WorkspaceAnchoredImageWriter.readProof(at: created.published.location) == created.published.proof
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
    for reference in placement.retainedReferences {
        try reference.authority.validateNamespaceBinding()
        guard try WorkspaceAnchoredImageWriter.readProof(at: reference.authority.location) == reference.proof else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
}

func discardEditorImageAssets(
    _ assets: [CreatedEditorImageAsset], rootURL: URL, eventHandler: EditorImageAssetDiscardEventHandler? = nil
) -> EditorImageAssetDiscardOutcome {
    SecurityScopedAccess.withAccess(to: rootURL) {
        var outcome = EditorImageAssetDiscardOutcome()
        for asset in assets where asset.claimDiscard() {
            let path = asset.fileURL.path(percentEncoded: false)
            if let eventHandler {
                do { try eventHandler(.willRename(originalLeafName: asset.leafName)) } catch {
                    outcome.issues.append("asset preserved at \(path) (\(error.localizedDescription))"); continue
                }
            }
            switch WorkspaceAnchoredImageWriter.rollback(asset.published) {
            case .removed: outcome.didChangeWorkspace = true
            case .alreadyMissing: break
            case .retainedDifferentEntry: outcome.issues
                .append("asset preserved at \(path) (entry changed after placement)")
            case let .indeterminate(reason): outcome.issues.append("asset preserved at \(path) (\(reason))")
            }
        }
        return outcome
    }
}

private func publishCreatedImage(
    _ data: Data, suggestedFilename: String, targetDirComponents: [String],
    targetDirRelativePath: String, rootAuthority: WorkspaceFileSystemRootAuthority
) throws -> CreatedEditorImageAsset {
    try validateEditorImageFilename(suggestedFilename)
    guard Int64(data.count) <= MarkdownImageAssetPolicy.maximumFileSizeBytes else {
        throw WorkspaceImageAssetStoreError.importedImageTooLarge(
            suggestedFilename, maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
        )
    }
    let published = try WorkspaceAnchoredImageWriter.publish(
        data: data, preferredFilename: suggestedFilename, inDirectory: targetDirRelativePath,
        under: rootAuthority, allowUniqueSuffix: true, maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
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

func validateEditorImageFilename(_ filename: String) throws {
    let leaf = URL(fileURLWithPath: filename).lastPathComponent
    guard !filename.utf8.contains(0), !leaf.isEmpty, leaf != ".",
          MarkdownImageAssetPolicy.isAllowedPathExtension((leaf as NSString).pathExtension)
    else { throw WorkspaceImageAssetStoreError.unsupportedImageType(filename) }
}

func editorImageAssetFolderComponents(_ path: String) throws -> [String] {
    guard !path.hasPrefix("/"), !path.utf8.contains(0) else {
        throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path)
    }
    var components: [String] = []
    for part in path.split(separator: "/", omittingEmptySubsequences: true) {
        if part == "." { continue }
        if part == ".." { throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path) }
        components.append(String(part))
    }
    guard !components.isEmpty else { throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path) }
    return components
}

func editorImageRelativePath(from directoryComponents: [String], to fileComponents: [String]) -> String {
    let shared = zip(directoryComponents, fileComponents).prefix { $0.utf8.elementsEqual($1.utf8) }.count
    return (Array(repeating: "..", count: directoryComponents.count - shared) + Array(fileComponents.dropFirst(shared)))
        .joined(separator: "/")
}

func readExternalImageFile(at fileURL: URL) throws -> Data {
    guard fileURL.isFileURL, !fileURL.path(percentEncoded: false).utf8.contains(0) else {
        throw WorkspaceImageAssetStoreError.unsupportedImageType(fileURL.lastPathComponent)
    }
    try validateEditorImageFilename(fileURL.lastPathComponent)
    let allowedTypes = MarkdownImageAssetPolicy.allowedPathExtensions.compactMap { UTType(filenameExtension: $0) }
    if let contentType = try fileURL.resourceValues(forKeys: [.contentTypeKey]).contentType,
       !allowedTypes.contains(where: { contentType.conforms(to: $0) })
    { throw WorkspaceImageAssetStoreError.unsupportedImageType(fileURL.lastPathComponent) }
    let descriptor = Darwin.open(
        fileURL.path(percentEncoded: false),
        O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK
    )
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { Darwin.close(descriptor) }
    var status = stat()
    guard Darwin.fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
        throw WorkspaceAnchoredFileSystemError.notRegularFile
    }
    let maxBytes = MarkdownImageAssetPolicy.maximumFileSizeBytes
    guard Int64(status.st_size) <= maxBytes else {
        throw WorkspaceImageAssetStoreError.importedImageTooLarge(fileURL.lastPathComponent, maximumBytes: maxBytes)
    }
    var data = Data()
    data.reserveCapacity(Int(status.st_size))
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard count > 0 else { break }
        guard Int64(data.count + count) <= maxBytes else {
            throw WorkspaceImageAssetStoreError.importedImageTooLarge(fileURL.lastPathComponent, maximumBytes: maxBytes)
        }
        data.append(contentsOf: buffer.prefix(count))
    }
    return data
}

func editorImagePNG(fromTIFF data: Data) throws -> Data {
    guard let firstPage = NSBitmapImageRep(data: data),
          let png = firstPage.representation(using: .png, properties: [:])
    else { throw EditorImagePasteError.cannotConvertTIFF }
    return png
}
