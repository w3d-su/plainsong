import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore

public enum WorkspaceDirectoryScannerError: LocalizedError, Equatable {
    case rootIsNotDirectory(URL), cannotEnumerate(URL)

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
        (self.snapshot, self.rootAuthority) = (snapshot, rootAuthority)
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
        try await capture(root: root.standardizedFileURL, pruning: .none, preserveSpelling: false).snapshot
    }

    /// Captures root authority and enumerates its canonical spelling on the same utility task.
    /// Namespace replacement during enumeration rejects the whole capture.
    public func snapshotCapture(root: URL) async throws -> WorkspaceDirectorySnapshotCapture {
        try await snapshotCapture(root: root, pruning: .none)
    }

    /// `snapshotCapture(root:)` that skips the directories `pruning` names without
    /// enumerating or inspecting anything under them.
    public func snapshotCapture(
        root: URL, pruning: WorkspaceScanPruning
    ) async throws -> WorkspaceDirectorySnapshotCapture {
        try await capture(root: root, pruning: pruning, preserveSpelling: true)
    }

    private func capture(
        root: URL, pruning: WorkspaceScanPruning, preserveSpelling: Bool
    ) async throws -> WorkspaceDirectorySnapshotCapture {
        try await WorkspaceFileSystemRootAuthority.withCapturedRoot(rootURL: root) { auth in
            try auth.validateCanonicalBinding()
            try Task.checkCancellation()
            let scanRoot = preserveSpelling ? auth.canonicalRootURL : root
            let entries = try auth.withRetainedRootDescriptor { rootFD -> [WorkspaceFileSnapshot.Entry] in
                var st = stat()
                guard Darwin.fstat(rootFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                    throw WorkspaceDirectoryScannerError.rootIsNotDirectory(scanRoot)
                }
                guard let fd = OwnedFD(taking: Darwin.openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)) else {
                    throw WorkspaceDirectoryScannerError.cannotEnumerate(scanRoot)
                }
                var walker = BulkDirectoryWalker(
                    root: scanRoot, dev: DarwinFS.deviceID(st.st_dev), pruning: .init(pruning), hook: entryVisitHook
                )
                try walker.scan(fd.rawValue, parent: "", ignored: false)
                return walker.entries
            }
            try Task.checkCancellation()
            try auth.validateCanonicalBinding()
            return .init(snapshot: .init(entries: entries), rootAuthority: auth)
        }
    }

    static func relativePaths(under root: URL, preservesLiteralEntrySpelling: Bool) -> (URL) -> String {
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(root.path(percentEncoded: false))
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        return { url in
            let path = WorkspaceRootContainment.normalizedDirectoryPath(
                (preservesLiteralEntrySpelling ? url : url.standardizedFileURL).path(percentEncoded: false)
            )
            if rootPath.hasLeadingPathSeparator, path.utf8.starts(with: prefix.utf8) {
                let suffix = path[path.utf8.index(path.startIndex, offsetBy: prefix.utf8.count)...]
                return suffix.containsPathSeparator ? suffix.splitOnPathSeparator()
                    .joined(separator: "/") : String(suffix)
            }
            return WorkspaceLiteralFileURL.relativePath(of: path, containedIn: rootPath) ?? ""
        }
    }
}

private struct BulkDirectoryWalker {
    struct Item {
        let name: String
        let kind: WorkspaceFileSystemItemKind
        let identity: WorkspaceFileSystemIdentity
        let modified: Date?
        let isHidden, needsMountStat: Bool
    }

    struct Subdir {
        let name, path: String
        let ignored: Bool
    }

    private static let imageExts: Set<String> = [
        "apng", "avif", "gif", "heic", "heif", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
    ]

    let root: URL
    let dev: UInt64
    let pruning: PreparedScanPruning
    let hook: (@Sendable (URL) -> Void)?
    var entries: [WorkspaceFileSnapshot.Entry] = []
    private var buffer = [UInt8](repeating: 0, count: 32 * 1024)

    init(root: URL, dev: UInt64, pruning: PreparedScanPruning, hook: (@Sendable (URL) -> Void)?) {
        (self.root, self.dev, self.pruning, self.hook) = (root, dev, pruning, hook)
    }

    mutating func scan(_ dirFD: Int32, parent: String, ignored: Bool) throws {
        var subdirs: [Subdir] = []
        if try enumerateBulk(dirFD, parent: parent, ignored: ignored, subdirs: &subdirs) {
            try scanFallback(dirFD, parent: parent, ignored: ignored, subdirs: &subdirs)
        }
        for sub in subdirs {
            try Task.checkCancellation()
            let raw = sub.name.withCStringPreservingErrno { Darwin.openat(
                dirFD,
                $0,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            ) }
            guard let fd = OwnedFD(taking: raw), !DarwinFS.hasBundleBit(fd.rawValue) else { continue }
            try scan(fd.rawValue, parent: sub.path, ignored: sub.ignored)
        }
    }

    private mutating func enumerateBulk(_ dirFD: Int32, parent: String, ignored: Bool,
                                        subdirs: inout [Subdir]) throws -> Bool
    {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID)
        common |= attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
        common |= attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_ERROR)
        (list.commonattr, list.dirattr) = (common, attrgroup_t(ATTR_DIR_MOUNTSTATUS))
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { raw -> Int32 in
                raw.baseAddress.map { Darwin.getattrlistbulk(dirFD, &list, $0, raw.count, 0) } ?? -1
            }
            if count == 0 { return false }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == ENOTSUP || code == EINVAL { return true }
                if parent.isEmpty { throw WorkspaceDirectoryScannerError.cannotEnumerate(root) }
                return false
            }
            for item in Self.parse(buffer, count: Int(count), dev: dev) {
                try handle(item, dirFD: dirFD, parent: parent, ignored: ignored, subdirs: &subdirs)
            }
        }
    }

    private mutating func handle(
        _ item: Item,
        dirFD: Int32,
        parent: String,
        ignored: Bool,
        subdirs: inout [Subdir]
    ) throws {
        try Task.checkCancellation()
        guard item.name != ".", item.name != ".." else { return }
        let path = parent.isEmpty ? item.name : "\(parent)/\(item.name)"
        let resolved: Item
        if let hook {
            hook(root.appendingPathComponent(path, isDirectory: item.kind == .directory))
            try Task.checkCancellation()
            guard let fresh = statItem(item.name, dirFD: dirFD, hidden: item.isHidden) else { return }
            resolved = fresh
        } else if item.needsMountStat, let mounted = statItem(item.name, dirFD: dirFD, hidden: item.isHidden) {
            resolved = mounted
        } else {
            resolved = item
        }
        let isDir = resolved.kind == .directory
        if item.isHidden { return }
        if pruning
            .skipsEntry(named: item.name, relativePath: path, isDirectory: isDir, insideIgnoredSubtree: ignored)
        {
            return
        }

        let exp = WorkspaceItemMutationExpectation(identity: resolved.identity, kind: resolved.kind)
        entries.append(.init(
            relativePath: path, kind: Self.classify(item.name, isDir: isDir), identity: Self.idString(exp),
            contentModificationDate: resolved.modified, mutationExpectation: exp
        ))
        if isDir, !isPackage(item.name, path: path) {
            subdirs.append(.init(
                name: item.name,
                path: path,
                ignored: ignored || WorkspaceIgnoredDirectories.contains(item.name)
            ))
        }
    }

    private func statItem(_ name: String, dirFD: Int32, hidden: Bool? = nil) -> Item? {
        var st = stat()
        guard name.withCStringPreservingErrno({ Darwin.fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0
        else { return nil }
        return Item(
            name: name, kind: .init(mode: st.st_mode & S_IFMT), identity: DarwinFS.identity(from: st),
            modified: Self.date(st.st_mtimespec),
            isHidden: hidden ?? (name.utf8.first == 0x2E || (st.st_flags & UInt32(UF_HIDDEN)) != 0),
            needsMountStat: false
        )
    }

    private mutating func scanFallback(_ dirFD: Int32, parent: String, ignored: Bool, subdirs: inout [Subdir]) throws {
        let dup = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dup >= 0, let dir = Darwin.fdopendir(dup) else {
            if dup >= 0 { Darwin.close(dup) }
            return
        }
        defer { Darwin.closedir(dir) }
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard name != ".", name != "..", let item = statItem(name, dirFD: dirFD) else { continue }
            try handle(item, dirFD: dirFD, parent: parent, ignored: ignored, subdirs: &subdirs)
        }
    }

    /// Asks the system only about a folder with an extension, because that takes far longer than listing one.
    /// Without an extension a folder is a package only by its bundle bit, which `scan` reads from the open folder.
    private func isPackage(_ name: String, path: String) -> Bool {
        guard Self.ext(name) != nil else { return false }
        return (try? root.appendingPathComponent(path, isDirectory: true).resourceValues(forKeys: [.isPackageKey])
            .isPackage) == true
    }

    private static func parse(_ buffer: [UInt8], count: Int, dev: UInt64) -> [Item] {
        var items: [Item] = []
        items.reserveCapacity(count)
        let setSize = MemoryLayout<attribute_set_t>.size
        buffer.withUnsafeBytes { raw in
            var off = 0
            for _ in 0 ..< count {
                guard off + 4 <= raw.count else { break }
                let len = Int(raw.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                guard len >= 4 + setSize, off + len <= raw.count else { break }
                if let item = parseEntry(raw, off: off, len: len, setSize: setSize, dev: dev) { items.append(item) }
                off += len
            }
        }
        return items
    }

    private static func parseEntry(_ raw: UnsafeRawBufferPointer, off: Int, len: Int, setSize: Int,
                                   dev: UInt64) -> Item?
    {
        var cur = off + 4
        let ret = raw.loadUnaligned(fromByteOffset: cur, as: attribute_set_t.self)
        cur += setSize
        let cmn = ret.commonattr
        if let err = read(raw, ATTR_CMN_ERROR, cmn, &cur, UInt32.self), err != 0 { return nil }
        guard (cmn & attrgroup_t(ATTR_CMN_NAME)) != 0 else { return nil }
        let ref = raw.loadUnaligned(fromByteOffset: cur, as: attrreference_t.self)
        let start = cur + Int(ref.attr_dataoffset), nLen = Int(ref.attr_length)
        cur += MemoryLayout<attrreference_t>.size
        guard start >= off, nLen > 0, start + nLen <= off + len else { return nil }
        let nb = UnsafeRawBufferPointer(rebasing: raw[start ..< (start + nLen)])
        guard let name = DarwinFS.entryName(nb.last == 0 ? nb.dropLast() : nb[...]) else { return nil }
        let devID = read(raw, ATTR_CMN_DEVID, cmn, &cur, dev_t.self).map(DarwinFS.deviceID) ?? dev
        let obj = read(raw, ATTR_CMN_OBJTYPE, cmn, &cur, fsobj_type_t.self).map(Int32.init)
        let kind: WorkspaceFileSystemItemKind = switch obj {
        case Int32(VREG.rawValue): .regularFile
        case Int32(VDIR.rawValue): .directory
        case Int32(VLNK.rawValue): .symbolicLink
        default: .other
        }
        let mod = read(raw, ATTR_CMN_MODTIME, cmn, &cur, timespec.self).map(date)
        let flags = read(raw, ATTR_CMN_FLAGS, cmn, &cur, UInt32.self) ?? 0
        let inode = read(raw, ATTR_CMN_FILEID, cmn, &cur, UInt64.self) ?? 0
        let mnt = (ret.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS)) != 0
            && (raw.loadUnaligned(fromByteOffset: cur, as: UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT)) != 0
        return Item(
            name: name, kind: kind, identity: .init(device: devID, inode: inode), modified: mod,
            isHidden: name.utf8.first == 0x2E || (flags & UInt32(UF_HIDDEN)) != 0,
            needsMountStat: mnt || (flags & UInt32(SF_FIRMLINK)) != 0
        )
    }

    private static func read<T>(
        _ raw: UnsafeRawBufferPointer,
        _ mask: Int32,
        _ cmn: attrgroup_t,
        _ cur: inout Int,
        _ ty: T.Type
    ) -> T? {
        guard (cmn & attrgroup_t(mask)) != 0 else { return nil }
        defer { cur += MemoryLayout<T>.size }
        return raw.loadUnaligned(fromByteOffset: cur, as: ty)
    }

    private static func classify(_ name: String, isDir: Bool) -> WorkspaceFileKind {
        if isDir { return .directory }
        guard let ex = ext(name) else { return .other }
        if ex == "md" || ex == "markdown" { return .markdown }
        return ex == "mdx" ? .mdx : (imageExts.contains(ex) ? .image : .other)
    }

    private static func ext(_ name: String) -> String? {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: 0x2E), dot != utf8.startIndex else { return nil }
        let after = utf8.index(after: dot)
        return after < utf8.endIndex ? WorkspaceIgnoredDirectories.asciiLowercased(String(name[after...])) : nil
    }

    private static func date(_ ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000)
    }

    private static func idString(_ exp: WorkspaceItemMutationExpectation) -> String {
        let kind = switch exp.kind {
        case .regularFile: "file"
        case .directory: "directory"
        case .symbolicLink: "symlink"
        case .other: "other"
        }
        return "fs:\(exp.identity.device):\(exp.identity.inode):\(kind)"
    }
}
