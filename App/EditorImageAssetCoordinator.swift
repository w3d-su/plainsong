import AppKit
import Darwin
import EditorKit
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

private typealias StoreError = WorkspaceImageAssetStoreError
private typealias ImageWriter = WorkspaceAnchoredImageWriter

enum NoFollowReadError: Error { case openFailed(Int32), notRegular, readFailed(Int32), tooLarge(Int64) }

func readRegularFileNoFollow(at url: URL, flags: Int32, maxBytes: Int64) throws -> Data {
    let fd = url.withUnsafeFileSystemRepresentation { $0.map { Darwin.open($0, flags) } ?? -1 }
    guard fd >= 0 else { throw NoFollowReadError.openFailed(errno) }; defer { Darwin.close(fd) }
    var st = stat()
    guard Darwin.fstat(fd, &st) == 0 else { throw NoFollowReadError.readFailed(errno) }
    guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else { throw NoFollowReadError.notRegular }
    guard Int64(st.st_size) <= maxBytes else { throw NoFollowReadError.tooLarge(Int64(st.st_size)) }
    var data = Data(); data.reserveCapacity(Int(st.st_size)); var buf = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let cnt = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if cnt < 0, errno == EINTR { continue }; guard cnt >= 0 else { throw NoFollowReadError.readFailed(errno) }
        if cnt == 0 { return data }
        guard Int64(data.count + cnt) <= maxBytes else { throw NoFollowReadError.tooLarge(Int64(data.count + cnt)) }
        data.append(contentsOf: buf.prefix(cnt))
    }
}

enum EditorImagePasteError: LocalizedError {
    case cannotConvertTIFF, documentChanged
    var errorDescription: String? {
        self == .cannotConvertTIFF ? "The TIFF image on the clipboard could not be converted to PNG."
            : "The document changed while preparing the image. Paste again at the current selection."
    }
}

enum EditorImageAssetDiscardEvent: Equatable { case willRename(originalLeafName: String) }
typealias EditorImageAssetDiscardEventHandler = @Sendable (EditorImageAssetDiscardEvent) throws -> Void

struct EditorImageAssetDiscardIssue: LocalizedError {
    let details: [String]
    var errorDescription: String? {
        "Plainsong preserved image data because it changed or could not be safely removed: " + details
            .joined(separator: "; ")
    }
}

struct EditorImageAssetPlacement {
    let relativePaths: [String], createdAssets: [CreatedEditorImageAsset], documentAuthority: PrepImgAuth
    let retainedReferences: [(authority: PrepImgAuth, proof: WorkspaceAnchoredImageProof)]
}

final class CreatedEditorImageAsset: @unchecked Sendable {
    let published: WorkspacePublishedImageAsset, lineage: EditorImageDirectoryLineage
    private let lock = NSLock()
    private var claimed = false
    init(published: WorkspacePublishedImageAsset, lineage: EditorImageDirectoryLineage) {
        self.published = published; self.lineage = lineage
    }

    var fileURL: URL {
        published.location.fileURL
    }

    var leafName: String {
        published.location.fileURL.lastPathComponent
    }

    func claimDiscard() -> Bool {
        lock.withLock { guard !claimed else { return false }; claimed = true; return true }
    }
}

struct EditorImageAssetPlacementRollbackError: LocalizedError {
    let originalDescription: String, cleanupDescriptions: [String], didChangeWorkspace: Bool
    init(wrapping error: Error, cleanupDescriptions: [String], didChangeWorkspace: Bool) {
        let prev = error as? Self; originalDescription = prev?.originalDescription ?? error.localizedDescription
        self.cleanupDescriptions = (prev?.cleanupDescriptions ?? []) + cleanupDescriptions
        self.didChangeWorkspace = (prev?.didChangeWorkspace ?? false) || didChangeWorkspace
            || !self.cleanupDescriptions.isEmpty
    }

    var errorDescription: String? {
        cleanupDescriptions.isEmpty ? originalDescription
            : "\(originalDescription) Cleanup also needs attention: \(cleanupDescriptions.joined(separator: "; "))"
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset], assetFolderRelativePath: String, rootURL: URL, currentFileURL: URL,
    rootAuthority capturedRootAuthority: FSRootAuthority? = nil
) throws -> EditorImageAssetPlacement {
    let scoped = capturedRootAuthority?.securityScopedURL ?? rootURL
    return try SecurityScopedAccess.withAccess(to: scoped) {
        let root = try capturedRootAuthority ?? FSRootAuthority(rootURL: rootURL, securityScopedURL: scoped)
        try root.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: rootURL)
        let docAuth = try PrepImgAuth(location: root.canonicalizedLocation(forFileURL: currentFileURL))
        return try placeEditorImageAssets(assets: assets, assetFolderRelativePath: assetFolderRelativePath,
                                          documentAuthority: docAuth, managesSecurityScope: false)
    }
}

func placeEditorImageAssets(
    assets: [EditorImageAsset], assetFolderRelativePath folderPath: String,
    documentAuthority docAuth: PrepImgAuth, managesSecurityScope: Bool = true
) throws -> EditorImageAssetPlacement {
    let run = {
        try docAuth.validate()
        let parts = folderPath.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        guard !folderPath.hasPrefix("/"), !folderPath.utf8.contains(0), !parts.isEmpty, !parts.contains("..") else {
            throw StoreError.assetFolderEscapesWorkspace(folderPath)
        }
        let curDir = docAuth.lineage.comps, targetComps = curDir + parts.map(String.init)
        let targetRel = targetComps.joined(separator: "/"), root = docAuth.location.rootAuthority
        var paths: [String] = [], created: [CreatedEditorImageAsset] = []
        var retained: [(PrepImgAuth, WorkspaceAnchoredImageProof)] = []
        let append: (Data, String) throws -> Void = { data, name in
            let item = try publishImage(data, name: name, comps: targetComps, rel: targetRel, root: root)
            created.append(item); paths.append(relPath(curDir, targetComps + [item.leafName]))
        }
        do {
            for asset in assets {
                try docAuth.validate()
                switch asset {
                case let .tiff(data, _):
                    guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else {
                        throw EditorImagePasteError.cannotConvertTIFF
                    }
                    try append(png, "image.png")
                case let .data(data, name): try append(data, name)
                case let .file(url):
                    try SecurityScopedAccess.withAccess(to: url) {
                        if let loc = try? root.canonicalizedLocation(forFileURL: url) {
                            try checkFilename(loc.fileURL.lastPathComponent)
                            let src = try PrepImgAuth(location: loc), proof = try ImageWriter.readProof(at: loc)
                            guard proof.identity == src.identity else { throw WSFSError.namespaceChanged }
                            try docAuth.validate(); try src.validate(); retained.append((src, proof))
                            paths.append(relPath(curDir, editorImagePathComps(loc.relativePath)))
                        } else { try append(readExternalImage(at: url), url.lastPathComponent) }
                    }
                }
                try docAuth.validate()
            }
        } catch {
            let (changed, issue) = discardEditorImageAssets(created, rootURL: docAuth.location.securityScopedURL)
            let rb = EditorImageAssetPlacementRollbackError(
                wrapping: error, cleanupDescriptions: issue?.details ?? [], didChangeWorkspace: changed
            )
            throw (rb.didChangeWorkspace || !rb.cleanupDescriptions.isEmpty) ? rb : error
        }
        return EditorImageAssetPlacement(
            relativePaths: paths, createdAssets: created, documentAuthority: docAuth, retainedReferences: retained
        )
    }
    return managesSecurityScope ? try withScopedImageLoc(docAuth.location, run) : try run()
}

func validateEditorImageAssetPlacementForCommit(_ placement: EditorImageAssetPlacement) throws {
    try placement.documentAuthority.validate()
    for item in placement.createdAssets {
        try item.lineage.validate()
        guard try ImageWriter.readProof(at: item.published.location) == item.published.proof else {
            throw WSFSError.namespaceChanged
        }
    }
    for ref in placement.retainedReferences {
        try ref.authority.validate(); guard try ImageWriter.readProof(at: ref.authority.location) == ref.proof
        else { throw WSFSError.namespaceChanged }
    }
}

func discardEditorImageAssets(
    _ assets: [CreatedEditorImageAsset], rootURL: URL, eventHandler: EditorImageAssetDiscardEventHandler? = nil
) -> (didChangeWorkspace: Bool, issue: EditorImageAssetDiscardIssue?) {
    SecurityScopedAccess.withAccess(to: rootURL) {
        var changed = false, issues: [String] = []
        for asset in assets where asset.claimDiscard() {
            let path = asset.fileURL.path(percentEncoded: false)
            if let eventHandler {
                do { try eventHandler(.willRename(originalLeafName: asset.leafName)) } catch {
                    issues.append("asset preserved at \(path) (\(error.localizedDescription))"); continue
                }
            }
            switch ImageWriter.rollback(asset.published) {
            case .removed: changed = true
            case .alreadyMissing: break
            case .retainedDifferentEntry: issues.append("asset preserved at \(path) (entry changed after placement)")
            case let .indeterminate(reason): issues.append("asset preserved at \(path) (\(reason))")
            }
        }
        return (changed, issues.isEmpty ? nil : EditorImageAssetDiscardIssue(details: issues))
    }
}

private func publishImage(
    _ data: Data, name: String, comps: [String], rel: String, root: FSRootAuthority
) throws -> CreatedEditorImageAsset {
    try checkFilename(name); let maxB = MarkdownImageAssetPolicy.maximumFileSizeBytes
    guard Int64(data.count) <= maxB else { throw StoreError.importedImageTooLarge(name, maximumBytes: maxB) }
    let pub = try ImageWriter.publish(
        data: data, preferredFilename: name, inDirectory: rel, under: root, allowUniqueSuffix: true, maximumBytes: maxB
    )
    do {
        return try CreatedEditorImageAsset(
            published: pub, lineage: EditorImageDirectoryLineage.capture(root: root, comps: comps)
        )
    } catch { _ = ImageWriter.rollback(pub); throw error }
}

private func checkFilename(_ name: String) throws {
    let leaf = URL(fileURLWithPath: name).lastPathComponent
    guard !name.utf8.contains(0), !leaf.isEmpty, leaf != ".",
          MarkdownImageAssetPolicy.isAllowedPathExtension((leaf as NSString).pathExtension)
    else { throw StoreError.unsupportedImageType(name) }
}

private let relPath: @Sendable ([String], [String]) -> String = { dir, file in
    let shared = zip(dir, file).prefix { $0.utf8.elementsEqual($1.utf8) }.count
    return (Array(repeating: "..", count: dir.count - shared) + Array(file.dropFirst(shared))).joined(separator: "/")
}

private func readExternalImage(at url: URL) throws -> Data {
    let name = url.lastPathComponent, path = url.path(percentEncoded: false)
    guard url.isFileURL, !path.utf8.contains(0) else { throw StoreError.unsupportedImageType(name) }
    try checkFilename(name)
    let allowed = MarkdownImageAssetPolicy.allowedPathExtensions.compactMap { UTType(filenameExtension: $0) }
    if let type = try url.resourceValues(forKeys: [.contentTypeKey]).contentType,
       !allowed.contains(where: { type.conforms(to: $0) }) { throw StoreError.unsupportedImageType(name) }
    let maxB = MarkdownImageAssetPolicy.maximumFileSizeBytes
    do {
        return try readRegularFileNoFollow(at: url,
                                           flags: O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, maxBytes: maxB)
    } catch let NoFollowReadError.openFailed(code), let NoFollowReadError.readFailed(code) {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    } catch NoFollowReadError.notRegular { throw WSFSError.notRegularFile } catch NoFollowReadError.tooLarge {
        throw StoreError.importedImageTooLarge(name, maximumBytes: maxB)
    }
}
