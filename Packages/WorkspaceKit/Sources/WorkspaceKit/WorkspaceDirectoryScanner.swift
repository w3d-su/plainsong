import Foundation
import WorkspaceCore

public enum WorkspaceDirectoryScannerError: LocalizedError, Equatable {
    case rootIsNotDirectory(URL)
    case cannotEnumerate(URL)

    public var errorDescription: String? {
        switch self {
        case let .rootIsNotDirectory(url):
            "\(url.lastPathComponent) is not a folder."
        case let .cannotEnumerate(url):
            "Could not read the contents of \(url.lastPathComponent)."
        }
    }
}

/// One off-main reload result whose snapshot and filesystem authority are installed together.
public struct WorkspaceDirectorySnapshotCapture: Sendable {
    public let snapshot: WorkspaceFileSnapshot
    public let rootAuthority: WorkspaceFileSystemRootAuthority

    public init(
        snapshot: WorkspaceFileSnapshot,
        rootAuthority: WorkspaceFileSystemRootAuthority
    ) {
        self.snapshot = snapshot
        self.rootAuthority = rootAuthority
    }
}

public struct WorkspaceDirectoryScanner: Sendable {
    private let entryVisitHook: @Sendable (URL) -> Void

    public init() {
        entryVisitHook = { _ in }
    }

    init(entryVisitHook: @escaping @Sendable (URL) -> Void) {
        self.entryVisitHook = entryVisitHook
    }

    public func snapshot(root: URL) async throws -> WorkspaceFileSnapshot {
        // Compatibility-only snapshot callers do not retain an authority. Keep their historic
        // alias resolution; WS3B's authority-bearing `snapshotCapture` below deliberately
        // receives the literal spelling unchanged.
        try await capture(root: root.standardizedFileURL, pruning: .none, preservesLiteralEntrySpelling: false).snapshot
    }

    /// Captures root authority and enumerates its canonical spelling on the same utility task.
    /// Namespace replacement during enumeration rejects the whole capture.
    public func snapshotCapture(root: URL) async throws -> WorkspaceDirectorySnapshotCapture {
        try await snapshotCapture(root: root, pruning: .none)
    }

    /// `snapshotCapture(root:)` that skips the directories `pruning` names without
    /// enumerating or inspecting anything under them.
    public func snapshotCapture(
        root: URL,
        pruning: WorkspaceScanPruning
    ) async throws -> WorkspaceDirectorySnapshotCapture {
        try await capture(root: root, pruning: pruning, preservesLiteralEntrySpelling: true)
    }

    private func capture(
        root: URL,
        pruning: WorkspaceScanPruning,
        preservesLiteralEntrySpelling: Bool
    ) async throws -> WorkspaceDirectorySnapshotCapture {
        try await WorkspaceFileSystemRootAuthority.withCapturedRoot(rootURL: root) { authority in
            try authority.validateCanonicalBinding()
            let snapshot = try Self.makeSnapshot(
                root: preservesLiteralEntrySpelling ? authority.canonicalRootURL : root,
                rootAuthority: authority,
                entryVisitHook: entryVisitHook,
                preservesLiteralEntrySpelling: preservesLiteralEntrySpelling,
                pruning: pruning
            )
            try authority.validateCanonicalBinding()
            return WorkspaceDirectorySnapshotCapture(snapshot: snapshot, rootAuthority: authority)
        }
    }

    private static func makeSnapshot(
        root: URL,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        entryVisitHook: @escaping @Sendable (URL) -> Void,
        preservesLiteralEntrySpelling: Bool,
        pruning: WorkspaceScanPruning = .none
    ) throws -> WorkspaceFileSnapshot {
        try Task.checkCancellation()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw WorkspaceDirectoryScannerError.rootIsNotDirectory(root)
        }

        let keys: [URLResourceKey] = [
            .contentModificationDateKey,
            .isDirectoryKey,
            .isHiddenKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else {
            throw WorkspaceDirectoryScannerError.cannotEnumerate(root)
        }

        let resourceKeys = Set(keys)
        let pathForEntry = relativePaths(under: root, preservesLiteralEntrySpelling: preservesLiteralEntrySpelling)
        var entries: [WorkspaceFileSnapshot.Entry] = []
        var siblings: [ListedEntry] = []
        var parentPath: Substring = ""
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            entryVisitHook(url)
            try Task.checkCancellation()
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: resourceKeys)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // Removed after the enumerator listed it (see the inspection below).
                continue
            }
            try Task.checkCancellation()
            if values.isHidden == true {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            let relativePath = pathForEntry(url)
            guard !relativePath.isEmpty else { continue }
            let separator = relativePath.lastPathSeparatorIndex
            let parent = relativePath[..<(separator ?? relativePath.startIndex)]
            let start = separator.map { relativePath.utf8.index(after: $0) } ?? relativePath.startIndex
            let name = String(relativePath[start...])
            // Before the per-entry anchored inspection: an ignored tree such as
            // `node_modules` is most of a web project's entries.
            let isDirectory = values.isDirectory == true
            if pruning.skipsEntry(named: name, relativePath: relativePath, isDirectory: isDirectory) {
                if isDirectory {
                    enumerator.skipDescendants()
                }
                continue
            }
            if siblings.count == 64 || !parent.utf8.elementsEqual(parentPath.utf8) {
                try appendSiblings(siblings, root: rootAuthority, to: &entries)
                siblings.removeAll(keepingCapacity: true)
                parentPath = parent
            }
            siblings.append(ListedEntry(
                url: url,
                relativePath: relativePath,
                name: name,
                modified: values.contentModificationDate
            ))
        }

        try appendSiblings(siblings, root: rootAuthority, to: &entries)
        try Task.checkCancellation()
        return WorkspaceFileSnapshot(entries: entries)
    }

    private typealias Identity = WorkspaceAnchoredFileSystem.DirectoryEntryIdentity

    private struct ListedEntry {
        let url: URL
        let relativePath: String
        let name: String
        let modified: Date?

        func sample(in parent: Int32) throws -> (Self, Identity)? {
            try Task.checkCancellation()
            do {
                return try (self, WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                    parentDescriptor: parent, component: name
                ))
            } catch WorkspaceAnchoredFileSystemError.missing {
                return nil
            }
        }

        func verifiedEntry(_ sampled: Identity, in parent: Int32) throws -> WorkspaceFileSnapshot.Entry? {
            try Task.checkCancellation()
            do {
                try WorkspaceAnchoredFileSystem.validateNameStillReferencesEntry(
                    parentDescriptor: parent, leaf: name, entry: sampled
                )
            } catch WorkspaceAnchoredFileSystemError.missing {
                return nil
            }
            let expectation = sampled.mutationExpectation
            return .init(
                relativePath: relativePath,
                kind: WorkspaceFileKind(url: url, isDirectory: sampled.isDirectory),
                identity: WorkspaceDirectoryScanner.identity(from: expectation),
                contentModificationDate: modified,
                mutationExpectation: expectation
            )
        }
    }

    private static func appendSiblings(
        _ siblings: [ListedEntry],
        root: WorkspaceFileSystemRootAuthority,
        to entries: inout [WorkspaceFileSnapshot.Entry]
    ) throws {
        guard let first = siblings.first else { return }
        let location = try root.location(relativePath: first.relativePath)
        do {
            try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: location, hooks: .production
                ) { chain, parent, _ in
                    let sampled = try siblings.compactMap { try $0.sample(in: parent) }
                    try chain.validateNamespace()
                    for (item, identity) in sampled {
                        if let entry = try item.verifiedEntry(identity, in: parent) {
                            entries.append(entry)
                        }
                    }
                    try chain.validateNamespace()
                }
            }
        } catch WorkspaceAnchoredFileSystemError.missing {
            return
        }
    }

    static func relativePaths(
        under root: URL,
        preservesLiteralEntrySpelling: Bool
    ) -> (URL) -> String {
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(root.path(percentEncoded: false))
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        return { url in
            let filePath = WorkspaceRootContainment.normalizedDirectoryPath(
                (preservesLiteralEntrySpelling ? url : url.standardizedFileURL).path(percentEncoded: false)
            )
            // The separator belongs to the prefix so sibling names stay distinct.
            if rootPath.hasLeadingPathSeparator, filePath.utf8.starts(with: prefix.utf8) {
                let start = filePath.utf8.index(filePath.startIndex, offsetBy: prefix.utf8.count)
                let suffix = filePath[start...]
                return suffix.containsPathSeparator ? suffix.splitOnPathSeparator()
                    .joined(separator: "/") : String(suffix)
            }
            return WorkspaceLiteralFileURL.relativePath(of: filePath, containedIn: rootPath) ?? ""
        }
    }

    private static func identity(from expectation: WorkspaceItemMutationExpectation) -> String {
        let kind = switch expectation.kind {
        case .regularFile:
            "file"
        case .directory:
            "directory"
        case .symbolicLink:
            "symlink"
        case .other:
            "other"
        }
        return "fs:\(expectation.identity.device):\(expectation.identity.inode):\(kind)"
    }
}
