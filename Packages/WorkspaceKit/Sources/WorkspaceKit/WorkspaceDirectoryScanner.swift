import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore

public enum WorkspaceDirectoryScannerError: LocalizedError, Equatable {
    case rootIsNotDirectory(URL)
    case cannotEnumerate(URL)

    public var errorDescription: String? {
        switch self {
        case let .rootIsNotDirectory(url): "\(url.lastPathComponent) is not a folder."
        case let .cannotEnumerate(url): "Could not read the contents of \(url.lastPathComponent)."
        }
    }
}

/// One off-main reload result whose snapshot and filesystem authority are installed together.
public struct WorkspaceDirectorySnapshotCapture: Sendable {
    public let snapshot: WorkspaceFileSnapshot
    public let rootAuthority: WorkspaceFileSystemRootAuthority

    public init(snapshot: WorkspaceFileSnapshot, rootAuthority: WorkspaceFileSystemRootAuthority) {
        self.snapshot = snapshot
        self.rootAuthority = rootAuthority
    }
}

public struct WorkspaceDirectoryScanner: Sendable {
    private let entryVisitHook: (@Sendable (URL) -> Void)?

    public init() {
        entryVisitHook = nil
    }

    init(entryVisitHook: @escaping @Sendable (URL) -> Void) {
        self.entryVisitHook = entryVisitHook
    }

    public func snapshot(root: URL) async throws -> WorkspaceFileSnapshot {
        try await capture(root: root.standardizedFileURL, pruning: .none, preservesLiteralEntrySpelling: false).snapshot
    }

    public func snapshotCapture(root: URL) async throws -> WorkspaceDirectorySnapshotCapture {
        try await snapshotCapture(root: root, pruning: .none)
    }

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
            let scanRoot = preservesLiteralEntrySpelling ? authority.canonicalRootURL : root
            let snapshot = try Self.makeSnapshot(
                root: scanRoot,
                rootAuthority: authority,
                entryVisitHook: entryVisitHook,
                pruning: PreparedScanPruning(pruning)
            )
            try authority.validateCanonicalBinding()
            return WorkspaceDirectorySnapshotCapture(snapshot: snapshot, rootAuthority: authority)
        }
    }

    private static func makeSnapshot(
        root: URL,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        entryVisitHook: (@Sendable (URL) -> Void)?,
        pruning: PreparedScanPruning
    ) throws -> WorkspaceFileSnapshot {
        try Task.checkCancellation()
        var entries: [WorkspaceFileSnapshot.Entry] = []
        entries.reserveCapacity(128)

        try rootAuthority.withRetainedRootDescriptor { rootFD in
            var rootStatus = stat()
            guard Darwin.fstat(rootFD, &rootStatus) == 0,
                  (rootStatus.st_mode & S_IFMT) == S_IFDIR
            else { throw WorkspaceDirectoryScannerError.rootIsNotDirectory(root) }
            let raw = Darwin.openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard let dirFD = OwnedFD(taking: raw) else {
                throw WorkspaceDirectoryScannerError.cannotEnumerate(root)
            }
            var walker = BulkDirectoryWalker(
                rootURL: root,
                defaultDevice: DarwinFS.deviceID(rootStatus.st_dev),
                pruning: pruning,
                entryVisitHook: entryVisitHook,
                entries: entries
            )
            try walker.scan(dirFD: dirFD.rawValue, parentPath: "", insideIgnored: false)
            entries = walker.entries
        }
        try Task.checkCancellation()
        return WorkspaceFileSnapshot(entries: entries)
    }

    static func relativePaths(under root: URL, preservesLiteralEntrySpelling: Bool) -> (URL) -> String {
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(root.path(percentEncoded: false))
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        return { url in
            let filePath = WorkspaceRootContainment.normalizedDirectoryPath(
                (preservesLiteralEntrySpelling ? url : url.standardizedFileURL).path(percentEncoded: false)
            )
            if rootPath.hasLeadingPathSeparator, filePath.utf8.starts(with: prefix.utf8) {
                let start = filePath.utf8.index(filePath.startIndex, offsetBy: prefix.utf8.count)
                let suffix = filePath[start...]
                return suffix.containsPathSeparator
                    ? suffix.splitOnPathSeparator().joined(separator: "/")
                    : String(suffix)
            }
            return WorkspaceLiteralFileURL.relativePath(of: filePath, containedIn: rootPath) ?? ""
        }
    }
}

private struct BulkDirectoryWalker {
    struct PendingSubdir { let name: String; let relativePath: String; let insideIgnored: Bool }
    struct ResolvedMetadata {
        let kind: WorkspaceFileSystemItemKind
        let identity: WorkspaceFileSystemIdentity
        let modified: Date?
    }

    let rootURL: URL
    let defaultDevice: UInt64
    let pruning: PreparedScanPruning
    let entryVisitHook: (@Sendable (URL) -> Void)?
    var entries: [WorkspaceFileSnapshot.Entry]
    private var buffer = [UInt8](repeating: 0, count: 32 * 1024)

    mutating func scan(dirFD: Int32, parentPath: String, insideIgnored: Bool) throws {
        var subdirs: [PendingSubdir] = []
        let needsFallback = try enumerateBulk(
            dirFD: dirFD, parentPath: parentPath, insideIgnored: insideIgnored, subdirs: &subdirs
        )
        if needsFallback {
            try scanFallback(dirFD: dirFD, parentPath: parentPath, insideIgnored: insideIgnored, subdirs: &subdirs)
        }
        for subdir in subdirs {
            try Task.checkCancellation()
            let raw = subdir.name.withCStringPreservingErrno {
                Darwin.openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard let childFD = OwnedFD(taking: raw) else { continue }
            try scan(dirFD: childFD.rawValue, parentPath: subdir.relativePath, insideIgnored: subdir.insideIgnored)
        }
    }

    private mutating func enumerateBulk(
        dirFD: Int32, parentPath: String, insideIgnored: Bool, subdirs: inout [PendingSubdir]
    ) throws -> Bool {
        var attrList = BulkAttrParser.attrList()
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.getattrlistbulk(dirFD, &attrList, base, raw.count, 0)
            }
            if count == 0 { return false }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == ENOTSUP || code == EINVAL { return true }
                if parentPath.isEmpty { throw WorkspaceDirectoryScannerError.cannotEnumerate(rootURL) }
                return false
            }
            for item in BulkAttrParser.parse(buffer, count: Int(count), defaultDevice: defaultDevice) {
                try handle(item, dirFD: dirFD, parentPath: parentPath, insideIgnored: insideIgnored, subdirs: &subdirs)
            }
        }
    }

    private mutating func handle(
        _ item: BulkDirectoryItem,
        dirFD: Int32,
        parentPath: String,
        insideIgnored: Bool,
        subdirs: inout [PendingSubdir]
    ) throws {
        try Task.checkCancellation()
        guard item.name != ".", item.name != ".." else { return }
        let relativePath = parentPath.isEmpty ? item.name : "\(parentPath)/\(item.name)"
        guard let resolved = try resolveMetadata(item, dirFD: dirFD, relativePath: relativePath) else { return }

        let isDirectory = resolved.kind == .directory
        let retainedChain = pruning.isActive && pruning.isRetainedOrAncestor(relativePath)
        if item.isHidden, !retainedChain { return }
        if pruning.skipsEntry(
            named: item.name, relativePath: relativePath,
            isDirectory: isDirectory, insideIgnoredSubtree: insideIgnored
        ) { return }

        let expectation = WorkspaceItemMutationExpectation(identity: resolved.identity, kind: resolved.kind)
        entries.append(WorkspaceFileSnapshot.Entry(
            relativePath: relativePath,
            kind: BulkAttrParser.classify(name: item.name, isDirectory: isDirectory),
            identity: BulkAttrParser.identityString(from: expectation),
            contentModificationDate: resolved.modified,
            mutationExpectation: expectation
        ))
        if isDirectory, !isPackageDirectory(name: item.name, relativePath: relativePath) {
            let childIgnored = insideIgnored || item.isHidden || WorkspaceIgnoredDirectories.contains(item.name)
            subdirs.append(PendingSubdir(name: item.name, relativePath: relativePath, insideIgnored: childIgnored))
        }
    }

    private func resolveMetadata(
        _ item: BulkDirectoryItem, dirFD: Int32, relativePath: String
    ) throws -> ResolvedMetadata? {
        if let entryVisitHook {
            let entryURL = rootURL.appendingPathComponent(relativePath, isDirectory: item.kind == .directory)
            entryVisitHook(entryURL)
            try Task.checkCancellation()
            var refreshed = stat()
            guard item.name.withCStringPreservingErrno({
                Darwin.fstatat(dirFD, $0, &refreshed, AT_SYMLINK_NOFOLLOW)
            }) == 0 else { return nil }
            return ResolvedMetadata(
                kind: WorkspaceFileSystemItemKind(mode: refreshed.st_mode & S_IFMT),
                identity: DarwinFS.identity(from: refreshed),
                modified: BulkAttrParser.date(from: refreshed.st_mtimespec)
            )
        }
        if item.needsMountStat {
            var mounted = stat()
            if item.name.withCStringPreservingErrno({ Darwin.fstatat(dirFD, $0, &mounted, AT_SYMLINK_NOFOLLOW) }) == 0 {
                return ResolvedMetadata(
                    kind: WorkspaceFileSystemItemKind(mode: mounted.st_mode & S_IFMT),
                    identity: DarwinFS.identity(from: mounted),
                    modified: BulkAttrParser.date(from: mounted.st_mtimespec)
                )
            }
        }
        return ResolvedMetadata(kind: item.kind, identity: item.identity, modified: item.modified)
    }

    private mutating func scanFallback(
        dirFD: Int32, parentPath: String, insideIgnored: Bool, subdirs: inout [PendingSubdir]
    ) throws {
        let dupFD = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            if dupFD >= 0 { Darwin.close(dupFD) }
            return
        }
        defer { Darwin.closedir(dir) }
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard name != ".", name != ".." else { continue }
            var status = stat()
            guard name.withCStringPreservingErrno({
                Darwin.fstatat(dirFD, $0, &status, AT_SYMLINK_NOFOLLOW)
            }) == 0 else { continue }
            let item = BulkDirectoryItem(
                name: name,
                kind: WorkspaceFileSystemItemKind(mode: status.st_mode & S_IFMT),
                identity: DarwinFS.identity(from: status),
                modified: BulkAttrParser.date(from: status.st_mtimespec),
                isHidden: name.utf8.first == 0x2E || (status.st_flags & UInt32(UF_HIDDEN)) != 0,
                needsMountStat: false
            )
            try handle(item, dirFD: dirFD, parentPath: parentPath, insideIgnored: insideIgnored, subdirs: &subdirs)
        }
    }

    private func isPackageDirectory(name: String, relativePath: String) -> Bool {
        guard let ext = BulkAttrParser.lowercasedExtension(of: name) else { return false }
        if BulkAttrParser.knownPackageExtensions.contains(ext) { return true }
        let url = rootURL.appendingPathComponent(relativePath, isDirectory: true)
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }
}
