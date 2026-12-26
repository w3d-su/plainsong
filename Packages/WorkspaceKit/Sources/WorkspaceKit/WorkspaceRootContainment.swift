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
        guard !path.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        guard !path.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(path) }
        guard !path.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(path) }
        if path.utf8.first != 0x2E, path.utf8.last != 0x2F,
           path.withCString({ strstr($0, "//") == nil && strstr($0, "/.") == nil })
        { return path }
        var components: [Substring] = []
        for component in path.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." { throw WorkspaceRootContainmentError.traversal(path) }
            components.append(component)
        }
        guard !components.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        return components.joined(separator: "/")
    }

    public static func containedURL(rootURL: URL, relativePath: String) throws -> URL {
        let normalized = try normalizedRelativePath(relativePath)
        let root = resolvedRootURL(rootURL)
        let rootPath = normalizedDirectoryPath(root.path(percentEncoded: false))
        let candidate = resolvedRootURL(root.appendingPathComponent(normalized, isDirectory: false))
        guard isResolvedPathContained(normalizedDirectoryPath(candidate.path(percentEncoded: false)), in: rootPath)
        else {
            throw WorkspaceRootContainmentError.symlinkEscape(relativePath)
        }
        return candidate
    }

    public static func containedURL(
        rootURL: URL, baseDirectoryRelativePath: String, sourcePath: String
    ) throws -> (fileURL: URL, workspaceRelativePath: String) {
        let source = sourcePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { throw WorkspaceRootContainmentError.emptyRelativePath }
        guard !source.hasLeadingPathSeparator else { throw WorkspaceRootContainmentError.absolutePath(source) }
        guard !source.utf8.contains(0) else { throw WorkspaceRootContainmentError.traversal(source) }

        let root = resolvedRootURL(rootURL)
        let rootPath = normalizedDirectoryPath(root.path(percentEncoded: false))
        let baseDir: URL
        let trimmedBase = baseDirectoryRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedBase.isEmpty || trimmedBase == "." {
            baseDir = root
        } else {
            baseDir = try resolvedRootURL(root.appendingPathComponent(
                normalizedRelativePath(trimmedBase),
                isDirectory: true
            ))
            guard isResolvedPathContained(normalizedDirectoryPath(baseDir.path(percentEncoded: false)), in: rootPath)
            else {
                throw WorkspaceRootContainmentError.symlinkEscape(trimmedBase)
            }
        }

        var components = baseDir.standardizedFileURL.pathComponents
        let rootCount = root.pathComponents.count
        for component in source.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                guard components.count > rootCount else { throw WorkspaceRootContainmentError.traversal(source) }
                components.removeLast()
            } else {
                components.append(String(component))
            }
        }
        let candidate = resolvedRootURL(URL(fileURLWithPath: NSString.path(withComponents: components)))
        let candidatePath = normalizedDirectoryPath(candidate.path(percentEncoded: false))
        guard isResolvedPathContained(candidatePath, in: rootPath) else {
            throw WorkspaceRootContainmentError.symlinkEscape(source)
        }
        return try (candidate, relativePathFromResolved(filePath: candidatePath, rootPath: rootPath))
    }

    public static func relativePath(for fileURL: URL, rootURL: URL) throws -> String {
        let rootPath = resolvedPath(of: rootURL)
        let filePath = resolvedPath(of: fileURL)
        guard isResolvedPathContained(filePath, in: rootPath)
        else { throw WorkspaceRootContainmentError.fileOutsideRoot }
        return try relativePathFromResolved(filePath: filePath, rootPath: rootPath)
    }

    public static func isContained(_ candidateURL: URL, in rootURL: URL) -> Bool {
        isResolvedPathContained(resolvedPath(of: candidateURL), in: resolvedPath(of: rootURL))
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

    private static func resolvedPath(of url: URL) -> String {
        normalizedDirectoryPath(resolvedRootURL(url).path(percentEncoded: false))
    }

    private static func isResolvedPathContained(_ candidatePath: String, in rootPath: String) -> Bool {
        if rootPath == "/" { return candidatePath.hasLeadingPathSeparator }
        return candidatePath == rootPath || (
            candidatePath.utf8.count > rootPath.utf8.count
                && candidatePath.utf8.starts(with: rootPath.utf8)
                && candidatePath.utf8[candidatePath.utf8.index(
                    candidatePath.utf8.startIndex, offsetBy: rootPath.utf8.count
                )] == 0x2F
        )
    }

    private static func relativePathFromResolved(filePath: String, rootPath: String) throws -> String {
        let tail = rootPath == "/" ? String(filePath.dropFirst()) :
            (String(filePath.utf8.dropFirst(rootPath.utf8.count + 1)) ?? "")
        return try normalizedRelativePath(tail)
    }
}
