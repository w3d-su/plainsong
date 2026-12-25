import Darwin
import Foundation
import WorkspaceCore

public enum WorkspaceRootContainmentError: Error, Equatable, Sendable {
    case emptyRelativePath
    case absolutePath(String)
    case traversal(String)
    case fileOutsideRoot
    case symlinkEscape(String)
}

/// Shared component-safe workspace-root containment rules.
public enum WorkspaceRootContainment {
    public static func normalizedRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty else {
            throw WorkspaceRootContainmentError.emptyRelativePath
        }
        guard !path.hasLeadingPathSeparator else {
            throw WorkspaceRootContainmentError.absolutePath(path)
        }
        guard !path.utf8.contains(0) else {
            throw WorkspaceRootContainmentError.traversal(path)
        }
        if path.utf8.first != 0x2E, path.utf8.last != 0x2F, path.withCString({
            strstr($0, "//") == nil && strstr($0, "/.") == nil
        }) {
            return path
        }

        var components: [Substring] = []
        for component in path.splitOnPathSeparator(omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..": throw WorkspaceRootContainmentError.traversal(path)
            default: components.append(component)
            }
        }
        guard !components.isEmpty else {
            throw WorkspaceRootContainmentError.emptyRelativePath
        }
        return components.joined(separator: "/")
    }

    /// Resolves `relativePath` under `rootURL` after rejecting `..` and verifying the final
    /// symlink-resolved location remains inside the root.
    public static func containedURL(rootURL: URL, relativePath: String) throws -> URL {
        let normalizedPath = try normalizedRelativePath(relativePath)
        let root = resolvedRootURL(rootURL)
        let rootPath = normalizedDirectoryPath(root.path(percentEncoded: false))
        let resolvedCandidate = root.appendingPathComponent(normalizedPath, isDirectory: false)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let candidatePath = normalizedDirectoryPath(resolvedCandidate.path(percentEncoded: false))
        guard isResolvedPathContained(candidatePath, in: rootPath) else {
            throw WorkspaceRootContainmentError.symlinkEscape(relativePath)
        }
        return resolvedCandidate
    }

    /// Resolves a document-relative Markdown image source against a base directory that is
    /// itself under the workspace root.
    public static func containedURL(
        rootURL: URL,
        baseDirectoryRelativePath: String,
        sourcePath: String
    ) throws -> (fileURL: URL, workspaceRelativePath: String) {
        let trimmedSource = sourcePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty else {
            throw WorkspaceRootContainmentError.emptyRelativePath
        }
        guard !trimmedSource.hasLeadingPathSeparator else {
            throw WorkspaceRootContainmentError.absolutePath(trimmedSource)
        }
        guard !trimmedSource.utf8.contains(0) else {
            throw WorkspaceRootContainmentError.traversal(trimmedSource)
        }

        let root = resolvedRootURL(rootURL)
        let rootPath = normalizedDirectoryPath(root.path(percentEncoded: false))
        let baseDirectory = try baseDirectoryURL(
            resolvedRoot: root,
            rootPath: rootPath,
            baseDirectoryRelativePath: baseDirectoryRelativePath
        )

        var components = baseDirectory.standardizedFileURL.pathComponents
        let rootComponentCount = root.pathComponents.count
        for component in trimmedSource.splitOnPathSeparator(omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..":
                guard components.count > rootComponentCount else {
                    throw WorkspaceRootContainmentError.traversal(trimmedSource)
                }
                components.removeLast()
            default:
                components.append(String(component))
            }
        }

        let resolvedCandidate = URL(fileURLWithPath: NSString.path(withComponents: components))
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let candidatePath = normalizedDirectoryPath(resolvedCandidate.path(percentEncoded: false))
        guard isResolvedPathContained(candidatePath, in: rootPath) else {
            throw WorkspaceRootContainmentError.symlinkEscape(trimmedSource)
        }

        let workspaceRelativePath = try relativePathFromResolved(
            filePath: candidatePath,
            rootPath: rootPath
        )
        return (resolvedCandidate, workspaceRelativePath)
    }

    public static func relativePath(for fileURL: URL, rootURL: URL) throws -> String {
        let rootPath = normalizedDirectoryPath(resolvedRootURL(rootURL).path(percentEncoded: false))
        let filePath = normalizedDirectoryPath(
            fileURL.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
        guard isResolvedPathContained(filePath, in: rootPath) else {
            throw WorkspaceRootContainmentError.fileOutsideRoot
        }
        return try relativePathFromResolved(filePath: filePath, rootPath: rootPath)
    }

    public static func isContained(_ candidateURL: URL, in rootURL: URL) -> Bool {
        let rootPath = normalizedDirectoryPath(resolvedRootURL(rootURL).path(percentEncoded: false))
        let candidatePath = normalizedDirectoryPath(
            candidateURL.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
        return isResolvedPathContained(candidatePath, in: rootPath)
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

    private static func isResolvedPathContained(_ candidatePath: String, in rootPath: String) -> Bool {
        if rootPath == "/" {
            return candidatePath.hasLeadingPathSeparator
        }
        return candidatePath == rootPath
            || (candidatePath.utf8.count > rootPath.utf8.count
                && candidatePath.utf8.starts(with: rootPath.utf8)
                && candidatePath.utf8[candidatePath.utf8.index(
                    candidatePath.utf8.startIndex,
                    offsetBy: rootPath.utf8.count
                )] == 0x2F)
    }

    private static func relativePathFromResolved(filePath: String, rootPath: String) throws -> String {
        if rootPath == "/" {
            return try normalizedRelativePath(String(filePath.dropFirst()))
        }
        let remainder = String(filePath.utf8.dropFirst(rootPath.utf8.count + 1)) ?? ""
        return try normalizedRelativePath(remainder)
    }

    private static func baseDirectoryURL(
        resolvedRoot: URL,
        rootPath: String,
        baseDirectoryRelativePath: String
    ) throws -> URL {
        let trimmed = baseDirectoryRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." {
            return resolvedRoot
        }
        let normalized = try normalizedRelativePath(trimmed)
        let directory = resolvedRoot.appendingPathComponent(normalized, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let directoryPath = normalizedDirectoryPath(directory.path(percentEncoded: false))
        guard isResolvedPathContained(directoryPath, in: rootPath) else {
            throw WorkspaceRootContainmentError.symlinkEscape(trimmed)
        }
        return directory
    }
}
