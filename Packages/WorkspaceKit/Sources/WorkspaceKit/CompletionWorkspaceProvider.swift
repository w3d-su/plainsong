import Foundation
import MarkdownCore

public enum CompletionWorkspaceProviderError: Error, Equatable {
    case currentFileOutsideWorkspace
    case workspaceEntryEscapesRoot(String)
}

/// Completion metadata depending on the installed workspace capture and current file location.
public struct CompletionWorkspaceBase: Sendable, Equatable {
    public let currentFilePath: String
    public let currentFileKind: FileKind?
    public let markdownFilePaths: [String]
    public let imageFilePaths: [String]
    public let frontmatterKeys: [String]

    public init(
        currentFilePath: String,
        currentFileKind: FileKind?,
        markdownFilePaths: [String],
        imageFilePaths: [String],
        frontmatterKeys: [String]
    ) {
        self.currentFilePath = currentFilePath
        self.currentFileKind = currentFileKind
        self.markdownFilePaths = markdownFilePaths
        self.imageFilePaths = imageFilePaths
        self.frontmatterKeys = frontmatterKeys
    }
}

public struct CompletionWorkspaceProvider: Sendable {
    public init() {}

    public func workspace(
        rootURL: URL,
        currentFileURL: URL,
        currentText: String,
        snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspace {
        let rootAuthority = try WorkspaceFileSystemRootAuthority(rootURL: rootURL)
        let currentFileLocation: WorkspaceFileSystemLocation
        do {
            currentFileLocation = try rootAuthority.canonicalizedLocation(forFileURL: currentFileURL)
        } catch {
            throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace
        }
        return try workspace(
            rootAuthority: rootAuthority,
            currentFileLocation: currentFileLocation,
            currentText: currentText,
            snapshot: snapshot
        )
    }

    public func workspace(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        currentFileLocation: WorkspaceFileSystemLocation,
        currentText: String,
        snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspace {
        try workspace(
            base: workspaceBase(
                rootAuthority: rootAuthority,
                currentFileLocation: currentFileLocation,
                snapshot: snapshot
            ),
            currentText: currentText
        )
    }

    public func workspaceBase(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        currentFileLocation: WorkspaceFileSystemLocation,
        snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspaceBase {
        guard currentFileLocation.rootAuthority == rootAuthority else {
            throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace
        }
        let currentRelativePath = currentFileLocation.relativePath
        let markdownPaths = snapshot.entries
            .filter { $0.kind == .markdown || $0.kind == .mdx }
            .map(\.relativePath)
            .sorted(by: byteOrderedPath)
        let imagePaths = snapshot.entries
            .filter { $0.kind == .image }
            .map(\.relativePath)
            .sorted(by: byteOrderedPath)
        for relativePath in markdownPaths + imagePaths {
            guard (try? rootAuthority.location(relativePath: relativePath)) != nil else {
                throw CompletionWorkspaceProviderError.workspaceEntryEscapesRoot(relativePath)
            }
        }
        let frontmatterKeys = try siblingFrontmatterKeys(
            rootAuthority: rootAuthority,
            currentRelativePath: currentRelativePath,
            markdownPaths: markdownPaths
        )

        return CompletionWorkspaceBase(
            currentFilePath: currentRelativePath,
            currentFileKind: FileKind(url: currentFileLocation.fileURL),
            markdownFilePaths: markdownPaths,
            imageFilePaths: imagePaths,
            frontmatterKeys: frontmatterKeys
        )
    }

    public func workspace(base: CompletionWorkspaceBase, currentText: String) -> CompletionWorkspace {
        CompletionWorkspace(
            currentFilePath: base.currentFilePath,
            markdownFilePaths: base.markdownFilePaths,
            imageFilePaths: base.imageFilePaths,
            currentFileHeadingAnchors: Self.headingAnchors(in: currentText),
            frontmatterKeys: base.frontmatterKeys,
            componentNames: base.currentFileKind == .mdx
                ? MDXImportParser.componentNames(in: currentText)
                : []
        )
    }

    public func workspace(
        rootURL: URL?,
        currentFileURL: URL?,
        currentText: String,
        tree: WorkspaceFileTree?
    ) throws -> CompletionWorkspace {
        guard let rootURL, let currentFileURL, let tree else {
            return CompletionWorkspace(
                currentFilePath: currentFileURL?.lastPathComponent,
                currentFileHeadingAnchors: Self.headingAnchors(in: currentText),
                componentNames: currentFileURL
                    .flatMap(FileKind.init(url:)) == .mdx ? MDXImportParser.componentNames(in: currentText) : []
            )
        }
        return try workspace(
            rootURL: rootURL,
            currentFileURL: currentFileURL,
            currentText: currentText,
            snapshot: WorkspaceFileSnapshot(entries: snapshotEntries(in: tree.root))
        )
    }
}

private extension CompletionWorkspaceProvider {
    static let siblingFrontmatterReadLimit = 50

    func snapshotEntries(in node: WorkspaceFileNode) -> [WorkspaceFileSnapshot.Entry] {
        var entries: [WorkspaceFileSnapshot.Entry] = []
        for child in node.children {
            entries.append(WorkspaceFileSnapshot.Entry(
                relativePath: child.relativePath,
                kind: child.kind,
                identity: child.id,
                contentModificationDate: child.contentModificationDate
            ))
            entries.append(contentsOf: snapshotEntries(in: child))
        }
        return entries
    }

    func siblingFrontmatterKeys(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        currentRelativePath: String,
        markdownPaths: [String]
    ) throws -> [String] {
        var keys: [String] = []
        var seen: Set<String> = []
        let currentPathKey = WorkspacePathByteKey(currentRelativePath)
        let siblingPaths = markdownPaths.lazy
            .filter { WorkspacePathByteKey($0) != currentPathKey }
            .prefix(Self.siblingFrontmatterReadLimit)

        try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            for relativePath in siblingPaths {
                try Task.checkCancellation()
                guard let text = try Self.frontmatterPrefixTextThrowing(
                    rootAuthority: rootAuthority,
                    relativePath: relativePath
                ) else { continue }
                for key in Self.frontmatterKeys(in: text) where seen.insert(key).inserted {
                    keys.append(key)
                }
            }
        }
        return keys
    }

    func byteOrderedPath(_ first: String, _ second: String) -> Bool {
        WorkspacePathByteKey(first) < WorkspacePathByteKey(second)
    }
}
