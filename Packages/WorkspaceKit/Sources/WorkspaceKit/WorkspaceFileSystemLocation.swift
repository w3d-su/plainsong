import Foundation
import WorkspaceCore

/// A lexical root-relative location permanently bound to one root authority.
public struct WorkspaceFileSystemLocation: Sendable, Hashable {
    public let rootAuthority: WorkspaceFileSystemRootAuthority
    public let relativePath: String
    public let fileURL: URL

    public var rootURL: URL {
        rootAuthority.canonicalRootURL
    }

    public var securityScopedURL: URL {
        rootAuthority.securityScopedURL
    }

    public init(rootURL: URL, relativePath: String, securityScopedURL: URL? = nil) throws {
        try self.init(
            rootAuthority: .init(rootURL: rootURL, securityScopedURL: securityScopedURL), relativePath: relativePath
        )
    }

    public init(fileURL: URL) throws {
        let path = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
        let parent = try WorkspaceLiteralFileURL.fileURL(
            path: WorkspaceLiteralFileURL.parentPath(of: path),
            isDirectory: true
        )
        try self.init(
            rootAuthority: .init(rootURL: parent, securityScopedURL: fileURL),
            relativePath: WorkspaceLiteralFileURL.leafName(of: path)
        )
    }

    init(rootAuthority: WorkspaceFileSystemRootAuthority, relativePath: String) throws {
        let norm = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        (self.rootAuthority, self.relativePath) = (rootAuthority, norm)
        let rootPath = WorkspaceRootContainment
            .normalizedDirectoryPath(rootAuthority.canonicalRootURL.path(percentEncoded: false))
        fileURL = WorkspaceLiteralFileURL.fileURL(
            path: rootPath == "/" ? "/\(norm)" : "\(rootPath)/\(norm)",
            isDirectory: false
        )
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rootAuthority == rhs.rootAuthority && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(rootAuthority)
        for byte in relativePath.utf8 {
            hasher.combine(byte)
        }
    }

    func sibling(named name: String) -> WorkspaceFileSystemLocation? {
        let parts = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        return try? .init(
            rootAuthority: rootAuthority,
            relativePath: (parts.dropLast().map(String.init) + [name]).joined(separator: "/")
        )
    }
}

/// Builds and decomposes file URLs without Foundation NFC→NFD normalization.
enum WorkspaceLiteralFileURL {
    private static let literalChars = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )

    /// Validates a user-visible URL before it crosses into a raw C-string path API. URL path
    /// access alone does not prove a file scheme, and an embedded NUL would truncate the path
    /// when passed to `open(2)`/`openat(2)`.
    static func absolutePath(of fileURL: URL) throws -> String {
        guard fileURL.isFileURL else { throw WorkspaceRootContainmentError.absolutePath(fileURL.absoluteString) }
        let path = fileURL.path(percentEncoded: false)
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        guard !path.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(path) }
        return path
    }

    static func fileURL(path: String, isDirectory: Bool) -> URL {
        precondition(path.hasLeadingPathSeparator && !path.utf8.contains(0))
        let encoded = path.addingPercentEncoding(withAllowedCharacters: literalChars) ?? path.utf8.map {
            literalChars.contains(UnicodeScalar($0)) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0)
        }.joined()
        let suffix = isDirectory && path != "/" && !path.hasTrailingPathSeparator ? "/" : ""
        guard let url = URL(string: "file://\(encoded)\(suffix)") else {
            preconditionFailure("Validated filesystem path could not form a lexical file URL")
        }
        return url
    }

    static func parentPath(of path: String) throws -> String {
        let (trimmed, sep) = try splitPath(path, missingSep: WorkspaceRootContainmentError.absolutePath(path))
        return sep == trimmed.startIndex ? "/" : String(trimmed[..<sep])
    }

    static func leafName(of path: String) throws -> String {
        let (trimmed, sep) = try splitPath(path, missingSep: WorkspaceRootContainmentError.emptyRelativePath)
        let leaf = String(trimmed[trimmed.utf8.index(after: sep)...])
        guard !leaf.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        return leaf
    }

    static func pathBytesMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL && lhs.path(percentEncoded: false).utf8
            .elementsEqual(rhs.path(percentEncoded: false).utf8)
    }

    /// Returns the literal root-relative spelling for an absolute child path, or `nil` when the
    /// child is not under the literal root. This deliberately compares each path component as
    /// UTF-8 bytes: Swift `String` equality and prefix APIs canonical-equate NFC and NFD, which
    /// would let a visually equivalent sibling cross a descriptor-authority containment check.
    /// An equal child and root is represented as the empty relative path.
    static func relativePath(of childPath: String, containedIn rootPath: String) -> String? {
        guard childPath.hasLeadingPathSeparator, rootPath.hasLeadingPathSeparator else { return nil }
        let child = childPath.splitOnPathSeparator(omittingEmptySubsequences: true)
        let root = rootPath.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard child.count >= root.count,
              zip(child, root).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return nil }
        return child.dropFirst(root.count).joined(separator: "/")
    }

    private static func splitPath(_ path: String, missingSep: Error) throws -> (String, String.Index) {
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        let trimmed = WorkspaceRootContainment.normalizedDirectoryPath(path)
        guard let sep = trimmed.lastPathSeparatorIndex else { throw missingSep }
        return (trimmed, sep)
    }
}
