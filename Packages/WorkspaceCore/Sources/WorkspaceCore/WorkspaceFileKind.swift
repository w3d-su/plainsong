import Foundation
import MarkdownCore

/// File kind used to filter and sort a workspace tree.
///
/// `image` is the authoring-tree classification (including SVG, HEIC, and TIFF).
/// It is wider than `MarkdownImageAssetPolicy`, which remains the preview raster allowlist.
public enum WorkspaceFileKind: Sendable, Equatable {
    case directory
    case markdown
    case mdx
    case image
    case other

    public init(url: URL, isDirectory: Bool) {
        if isDirectory {
            self = .directory
        } else if let fileKind = FileKind(url: url) {
            self = fileKind == .mdx ? .mdx : .markdown
        } else if Self.imageExtensions.contains(url.pathExtension.lowercased()) {
            self = .image
        } else {
            self = .other
        }
    }

    public var isEditableMarkdown: Bool {
        self == .markdown || self == .mdx
    }

    public var isVisibleByDefault: Bool {
        self != .other
    }

    private static let imageExtensions: Set<String> = [
        "apng", "avif", "gif", "heic", "heif", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
    ]
}
