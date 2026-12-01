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
        let root = root.standardizedFileURL
        try Task.checkCancellation()

        return try await withThrowingTaskGroup(of: WorkspaceFileSnapshot.self) { group in
            group.addTask(priority: .utility) {
                let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
                try authority.validateCanonicalBinding()
                let snapshot = try Self.makeSnapshot(
                    root: root,
                    rootAuthority: authority,
                    entryVisitHook: entryVisitHook,
                    preservesLiteralEntrySpelling: false
                )
                try authority.validateCanonicalBinding()
                return snapshot
            }
            defer { group.cancelAll() }

            guard let snapshot = try await group.next() else {
                throw CancellationError()
            }
            try Task.checkCancellation()
            return snapshot
        }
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
        try Task.checkCancellation()

        return try await withThrowingTaskGroup(of: WorkspaceDirectorySnapshotCapture.self) { group in
            group.addTask(priority: .utility) {
                let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
                try authority.validateCanonicalBinding()
                let snapshot = try Self.makeSnapshot(
                    root: authority.canonicalRootURL,
                    rootAuthority: authority,
                    entryVisitHook: entryVisitHook,
                    preservesLiteralEntrySpelling: true,
                    pruning: pruning
                )
                try authority.validateCanonicalBinding()
                return WorkspaceDirectorySnapshotCapture(
                    snapshot: snapshot,
                    rootAuthority: authority
                )
            }
            defer { group.cancelAll() }

            guard let capture = try await group.next() else {
                throw CancellationError()
            }
            try Task.checkCancellation()
            return capture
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
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(root.path(percentEncoded: false))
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

            let relativePath = Self.relativePath(
                for: url,
                rootPath: rootPath,
                preservesLiteralEntrySpelling: preservesLiteralEntrySpelling
            )
            guard !relativePath.isEmpty else { continue }
            // Before the per-entry anchored inspection: an ignored tree such as
            // `node_modules` is most of a web project's entries.
            let isDirectory = values.isDirectory == true
            if pruning.skipsEntry(named: url.lastPathComponent, relativePath: relativePath, isDirectory: isDirectory) {
                if isDirectory {
                    enumerator.skipDescendants()
                }
                continue
            }
            let separator = relativePath.lastPathSeparatorIndex
            let parent = relativePath[..<(separator ?? relativePath.startIndex)]
            if siblings.count == 64 || !parent.utf8.elementsEqual(parentPath.utf8) {
                try appendSiblings(siblings, root: rootAuthority, to: &entries)
                siblings.removeAll(keepingCapacity: true)
                parentPath = parent
            }
            let start = separator.map { relativePath.utf8.index(after: $0) } ?? relativePath.startIndex
            siblings.append(ListedEntry(
                url: url,
                relativePath: relativePath,
                name: String(relativePath[start...]),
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

    static func relativePath(
        for url: URL,
        root: URL,
        preservesLiteralEntrySpelling: Bool
    ) -> String {
        // Strip only separator syntax; unlike `standardizedFileURL`, this preserves every
        // Unicode code unit in the root and entry names.
        relativePath(
            for: url, rootPath: WorkspaceRootContainment.normalizedDirectoryPath(root.path(percentEncoded: false)),
            preservesLiteralEntrySpelling: preservesLiteralEntrySpelling
        )
    }

    private static func relativePath(
        for url: URL,
        rootPath: String,
        preservesLiteralEntrySpelling: Bool
    ) -> String {
        let filePath = WorkspaceRootContainment.normalizedDirectoryPath(
            (preservesLiteralEntrySpelling ? url : url.standardizedFileURL)
                .path(percentEncoded: false)
        )
        return WorkspaceLiteralFileURL.relativePath(of: filePath, containedIn: rootPath) ?? ""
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
