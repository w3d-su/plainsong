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

/// Display identity for a tree row. This is not file-operation authority.
public enum WorkspaceDisplayNodeID {
    public static func make(identity: String?, relativePath: String) -> String {
        guard let identity else {
            return fallbackPrefix + WorkspacePathByteKey(relativePath).asciiHex
        }
        if isReserved(identity) {
            return escapedPrefix + WorkspacePathByteKey(identity).asciiHex
        }
        return identity
    }

    static func disambiguated(_ nodeID: String, relativePath: String) -> String {
        duplicatePrefix
            + WorkspacePathByteKey(nodeID).asciiHex
            + ":"
            + WorkspacePathByteKey(relativePath).asciiHex
    }

    static let root = "__workspace_root__"

    private static let fallbackPrefix = "__workspace_path_bytes__:"
    private static let duplicatePrefix = "__workspace_duplicate_identity__:"
    private static let escapedPrefix = "__workspace_escaped_identity__:"

    private static func isReserved(_ identity: String) -> Bool {
        identity == root
            || identity.hasPrefix(fallbackPrefix)
            || identity.hasPrefix(duplicatePrefix)
            || identity.hasPrefix(escapedPrefix)
    }
}
