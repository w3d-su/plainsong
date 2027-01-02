import Darwin
import Foundation
import WorkspaceCore

public enum WorkspaceRootContainmentError: Error, Equatable, Sendable {
    case emptyRelativePath, fileOutsideRoot
    case absolutePath(String), traversal(String), symlinkEscape(String)
}

/// Shared component-safe workspace-root containment rules.
public enum WorkspaceRootContainment {
    public static func normalizedRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        guard !path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        guard !path.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(path) }
        if path.utf8.first != 0x2E, path.utf8.last != 0x2F,
           path.withCString({ strstr($0, "//") == nil && strstr($0, "/.") == nil }) { return path }
        var comps: [Substring] = []
        for comp in path.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if comp == "." { continue }
            if comp == ".." { throw WorkspaceRootContainmentError.traversal(path) }
            comps.append(comp)
        }
        guard !comps.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        return comps.joined(separator: "/")
    }

    /// Resolves `relativePath` under `rootURL` after rejecting `..` and verifying the final
    /// symlink-resolved location remains inside the root.
    public static func containedURL(rootURL: URL, relativePath: String) throws -> URL {
        let normalized = try normalizedRelativePath(relativePath)
        let root = resolvedRootURL(rootURL)
        let candidate = resolvedRootURL(root.appendingPathComponent(normalized, isDirectory: false))
        guard isContainedPath(normalizedPath(candidate), in: normalizedPath(root)) else {
            throw WorkspaceRootContainmentError.symlinkEscape(relativePath)
        }
        return candidate
    }

    /// Resolves a document-relative Markdown image source against a base directory that is
    /// itself under the workspace root. Allows intermediate `..` only while the final
    /// symlink-resolved URL remains contained. `source` is used as given: a file name can
    /// begin with a space or a line feed, so callers trim Markdown source before decoding it.
    public static func containedURL(
        rootURL: URL, baseDirectoryRelativePath: String, sourcePath source: String
    ) throws -> (fileURL: URL, workspaceRelativePath: String) {
        guard !source.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        guard !source.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(source) }
        guard !source.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(source) }

        let root = resolvedRootURL(rootURL)
        let rootPath = normalizedPath(root)
        let trimmedBase = baseDirectoryRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseDir: URL = if trimmedBase.isEmpty || trimmedBase == "." {
            root
        } else {
            try resolvedRootURL(root.appendingPathComponent(normalizedRelativePath(trimmedBase), isDirectory: true))
        }
        guard isContainedPath(normalizedPath(baseDir), in: rootPath) else {
            throw WorkspaceRootContainmentError.symlinkEscape(trimmedBase)
        }

        var comps = baseDir.standardizedFileURL.pathComponents
        let rootCount = root.pathComponents.count
        for comp in source.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if comp == "." { continue }
            if comp == ".." {
                guard comps.count > rootCount else { throw WorkspaceRootContainmentError.traversal(source) }
                comps.removeLast()
            } else { comps.append(String(comp)) }
        }
        let candidate = resolvedRootURL(URL(fileURLWithPath: NSString.path(withComponents: comps)))
        let candidatePath = normalizedPath(candidate)
        guard isContainedPath(candidatePath, in: rootPath) else {
            throw WorkspaceRootContainmentError.symlinkEscape(source)
        }
        return try (candidate, relativePathFromResolved(candidatePath, rootPath: rootPath))
    }

    public static func relativePath(for fileURL: URL, rootURL: URL) throws -> String {
        let rootPath = normalizedPath(resolvedRootURL(rootURL))
        let filePath = normalizedPath(resolvedRootURL(fileURL))
        guard isContainedPath(filePath, in: rootPath) else { throw WorkspaceRootContainmentError.fileOutsideRoot }
        return try relativePathFromResolved(filePath, rootPath: rootPath)
    }

    public static func isContained(_ candidateURL: URL, in rootURL: URL) -> Bool {
        isContainedPath(normalizedPath(resolvedRootURL(candidateURL)), in: normalizedPath(resolvedRootURL(rootURL)))
    }

    public static func resolvedRootURL(_ rootURL: URL) -> URL {
        rootURL.standardizedFileURL.resolvingSymlinksInPath()
    }

    public static func normalizedDirectoryPath(_ path: String) -> String {
        guard path != "/" else { return path }
        var result = path
        while result.hasTrailingPathSeparator {
            result.unicodeScalars.removeLast()
        }
        return result
    }

    private static func normalizedPath(_ url: URL) -> String {
        normalizedDirectoryPath(url.path(percentEncoded: false))
    }

    private static func isContainedPath(_ candidate: String, in root: String) -> Bool {
        if root == "/" { return candidate.hasLeadingPathSeparator }
        return candidate == root || (
            candidate.utf8.count > root.utf8.count && candidate.utf8.starts(with: root.utf8)
                && candidate.utf8[candidate.utf8.index(candidate.utf8.startIndex, offsetBy: root.utf8.count)] == 0x2F
        )
    }

    private static func relativePathFromResolved(_ filePath: String, rootPath: String) throws -> String {
        let tail = rootPath == "/"
            ? String(filePath.dropFirst())
            : (String(filePath.utf8.dropFirst(rootPath.utf8.count + 1)) ?? "")
        return try normalizedRelativePath(tail)
    }
}
