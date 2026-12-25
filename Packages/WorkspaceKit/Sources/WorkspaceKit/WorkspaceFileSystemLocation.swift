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
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: rootURL, securityScopedURL: securityScopedURL),
            relativePath: relativePath
        )
    }

    public init(fileURL: URL) throws {
        let path = try WorkspaceLiteralFileURL.absolutePath(of: fileURL)
        let parentURL = try WorkspaceLiteralFileURL.fileURL(
            path: WorkspaceLiteralFileURL.parentPath(of: path),
            isDirectory: true
        )
        try self.init(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: parentURL, securityScopedURL: fileURL),
            relativePath: WorkspaceLiteralFileURL.leafName(of: path)
        )
    }

    init(rootAuthority: WorkspaceFileSystemRootAuthority, relativePath: String) throws {
        let normalized = try WorkspaceRootContainment.normalizedRelativePath(relativePath)
        self.rootAuthority = rootAuthority
        self.relativePath = normalized
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(
            rootAuthority.canonicalRootURL.path(percentEncoded: false)
        )
        let fullPath = rootPath == "/" ? "/\(normalized)" : "\(rootPath)/\(normalized)"
        fileURL = WorkspaceLiteralFileURL.fileURL(path: fullPath, isDirectory: false)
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
        let components = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard !components.isEmpty else { return nil }
        let parent = components.dropLast().map(String.init)
        return try? WorkspaceFileSystemLocation(
            rootAuthority: rootAuthority,
            relativePath: (parent + [name]).joined(separator: "/")
        )
    }
}

/// Builds and decomposes file URLs without Foundation NFC→NFD normalization.
enum WorkspaceLiteralFileURL {
    private static let literalPathCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )

    static func absolutePath(of fileURL: URL) throws -> String {
        guard fileURL.isFileURL else { throw WorkspaceRootContainmentError.absolutePath(fileURL.absoluteString) }
        let path = fileURL.path(percentEncoded: false)
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        guard !path.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(path) }
        return path
    }

    static func fileURL(path: String, isDirectory: Bool) -> URL {
        precondition(path.hasLeadingPathSeparator, "Filesystem URL paths must be absolute")
        precondition(!path.utf8.contains(0), "Filesystem URL paths may not contain NUL")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: literalPathCharacters)
            ?? path.utf8.map {
                literalPathCharacters.contains(UnicodeScalar($0))
                    ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0)
            }.joined()
        let suffix = isDirectory && path != "/" && !path.hasTrailingPathSeparator ? "/" : ""
        guard let url = URL(string: "file://\(encoded)\(suffix)") else {
            preconditionFailure("Validated filesystem path could not form a lexical file URL")
        }
        return url
    }

    static func parentPath(of path: String) throws -> String {
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        let trimmed = WorkspaceRootContainment.normalizedDirectoryPath(path)
        guard let sep = trimmed.lastPathSeparatorIndex else { throw WorkspaceRootContainmentError.absolutePath(path) }
        return sep == trimmed.startIndex ? "/" : String(trimmed[..<sep])
    }

    static func leafName(of path: String) throws -> String {
        guard path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        let trimmed = WorkspaceRootContainment.normalizedDirectoryPath(path)
        guard let sep = trimmed.lastPathSeparatorIndex else { throw WorkspaceRootContainmentError.emptyRelativePath }
        let leaf = String(trimmed[trimmed.utf8.index(after: sep)...])
        guard !leaf.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        return leaf
    }

    static func pathBytesMatch(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL
            && lhs.path(percentEncoded: false).utf8.elementsEqual(rhs.path(percentEncoded: false).utf8)
    }

    static func relativePath(of childPath: String, containedIn rootPath: String) -> String? {
        guard childPath.hasLeadingPathSeparator, rootPath.hasLeadingPathSeparator else { return nil }
        let child = childPath.splitOnPathSeparator(omittingEmptySubsequences: true)
        let root = rootPath.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard child.count >= root.count, zip(child, root).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else {
            return nil
        }
        return child.dropFirst(root.count).joined(separator: "/")
    }
}
