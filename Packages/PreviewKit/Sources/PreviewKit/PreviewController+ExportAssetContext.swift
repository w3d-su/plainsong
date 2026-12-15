import Foundation
import PreviewKitContracts

/// The asset containment context a render carries (`docs/export-gates.md` D3): the
/// allowed root the `asset://` handler may serve and the workspace-relative base
/// directory relative image URLs resolve against. Moved out of PreviewController.swift
/// to keep it under the file-length budget.
extension PreviewController {
    public nonisolated static func exportAssetAccess(
        fileURL: URL?, workspaceRootURL: URL?
    ) -> PreviewAssetAccessContext? {
        guard let root = assetContext(fileURL: fileURL, workspaceRootURL: workspaceRootURL).allowedRoot else {
            return nil
        }
        return PreviewAssetAccessContext(
            allowedRoot: root, rootToken: UUID(), grantIdentity: UUID(), accessGeneration: 1
        )
    }

    public nonisolated static func exportAssetBytes(at url: URL,
                                                    within access: PreviewAssetAccessContext) throws -> Data
    {
        guard url.isFileURL else { throw PreviewAssetReadFailure.outsideRoot }
        let file = try AssetContainment.fileURL(url, isContainedIn: access.allowedRoot)
        if AssetURLPolicy.isSVG(file) {
            return try DirectPreviewAssetReader.svgBytes(
                at: file, maximumByteCount: Int(AssetURLPolicy.maximumPreviewByteCount(for: file))
            )
        }
        return try AssetURLPolicy.loadAsset(at: file).data
    }

    nonisolated static func assetContext(fileURL: URL?, workspaceRootURL: URL?) -> PreviewAssetContext {
        guard let fileURL = fileURL?.standardizedFileURL else {
            return PreviewAssetContext(allowedRoot: workspaceRootURL?.standardizedFileURL, baseDir: nil)
        }

        guard let workspaceRootURL = workspaceRootURL?.standardizedFileURL,
              fileURL.isDescendant(of: workspaceRootURL)
        else {
            return PreviewAssetContext(
                allowedRoot: fileURL.deletingLastPathComponent().standardizedFileURL,
                baseDir: nil
            )
        }

        return PreviewAssetContext(
            allowedRoot: workspaceRootURL,
            baseDir: fileURL.deletingLastPathComponent().pathRelative(to: workspaceRootURL)
        )
    }

    /// Directory authority comes only from the supplied grant. A nil grant does not
    /// promote the file parent into an asset root.
    nonisolated static func grantedAssetContext(
        fileURL: URL?,
        access: PreviewAssetAccessContext?
    ) -> PreviewAssetContext {
        guard let access else {
            return PreviewAssetContext(allowedRoot: nil, baseDir: nil)
        }
        guard let fileURL = fileURL?.standardizedFileURL else {
            return PreviewAssetContext(allowedRoot: access.allowedRoot, baseDir: nil)
        }
        return PreviewAssetContext(
            allowedRoot: access.allowedRoot,
            baseDir: fileURL.deletingLastPathComponent().pathRelative(to: access.allowedRoot)
        )
    }
}

struct PreviewAssetContext: Equatable {
    let allowedRoot: URL?
    let baseDir: String?
}

private extension URL {
    func isDescendant(of rootURL: URL) -> Bool {
        let candidatePath = standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let rootPath = Self.normalizedDirectoryPath(
            rootURL.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
        return candidatePath == rootPath || candidatePath.hasPrefix("\(rootPath)/")
    }

    /// Both ends resolve symlinks, as `isDescendant(of:)` and the `asset://` resolver do:
    /// a root and a file spelled through different links (`/var` and `/private/var`, a
    /// linked project folder) otherwise share no prefix and the base directory is lost.
    func pathRelative(to rootURL: URL) -> String? {
        let rootPath = Self.normalizedDirectoryPath(
            rootURL.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
        let candidatePath = standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        guard candidatePath == rootPath || candidatePath.hasPrefix("\(rootPath)/") else { return nil }

        var relativePath = String(candidatePath.dropFirst(rootPath.count))
        if relativePath.hasPrefix("/") {
            relativePath.removeFirst()
        }
        while relativePath.hasSuffix("/") {
            relativePath.removeLast()
        }
        return relativePath.isEmpty ? nil : relativePath
    }

    static func normalizedDirectoryPath(_ path: String) -> String {
        guard path != "/" else { return path }
        var normalized = path
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }
}
