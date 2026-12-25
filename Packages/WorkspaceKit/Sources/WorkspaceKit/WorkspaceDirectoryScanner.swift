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
        var bulkBuffer = [UInt8](repeating: 0, count: 32 * 1024)

        try rootAuthority.withRetainedRootDescriptor { rootFD in
            var rootStatus = stat()
            guard Darwin.fstat(rootFD, &rootStatus) == 0,
                  (rootStatus.st_mode & S_IFMT) == S_IFDIR
            else {
                throw WorkspaceDirectoryScannerError.rootIsNotDirectory(root)
            }
            // Open a fresh seekable cursor at the root so concurrent scans never share lseek state.
            let raw = Darwin.openat(rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard let dirFD = OwnedFD(taking: raw) else {
                throw WorkspaceDirectoryScannerError.cannotEnumerate(root)
            }
            var walker = BulkDirectoryWalker(
                rootURL: root,
                defaultDevice: DarwinFS.deviceID(rootStatus.st_dev),
                pruning: pruning,
                entryVisitHook: entryVisitHook
            )
            try walker.scan(
                dirFD: dirFD.rawValue,
                parentRelativePath: "",
                insideIgnoredOrHidden: false,
                buffer: &bulkBuffer,
                entries: &entries
            )
        }

        try Task.checkCancellation()
        return WorkspaceFileSnapshot(entries: entries)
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
            if rootPath.hasLeadingPathSeparator, filePath.utf8.starts(with: prefix.utf8) {
                let start = filePath.utf8.index(filePath.startIndex, offsetBy: prefix.utf8.count)
                let suffix = filePath[start...]
                return suffix.containsPathSeparator ? suffix.splitOnPathSeparator().joined(separator: "/") : String(suffix)
            }
            return WorkspaceLiteralFileURL.relativePath(of: filePath, containedIn: rootPath) ?? ""
        }
    }
}

private struct BulkDirectoryWalker {
    let rootURL: URL
    let defaultDevice: UInt64
    let pruning: PreparedScanPruning
    let entryVisitHook: (@Sendable (URL) -> Void)?

    private struct BulkItem {
        let name: String
        let kind: WorkspaceFileSystemItemKind
        let identity: WorkspaceFileSystemIdentity
        let modified: Date?
        let isHidden: Bool
        let needsMountStat: Bool
    }

    mutating func scan(
        dirFD: Int32,
        parentRelativePath: String,
        insideIgnoredOrHidden: Bool,
        buffer: inout [UInt8],
        entries: inout [WorkspaceFileSnapshot.Entry]
    ) throws {
        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        common |= attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
        common |= attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
        common |= attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_ERROR)
        attrList.commonattr = common
        attrList.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)

        var subdirs: [(name: String, relativePath: String, insideIgnored: Bool)] = []
        var usedFallback = false

        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.getattrlistbulk(dirFD, &attrList, base, raw.count, 0)
            }
            if count == 0 { break }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == ENOTSUP || code == EINVAL {
                    usedFallback = true
                    break
                }
                if parentRelativePath.isEmpty {
                    throw WorkspaceDirectoryScannerError.cannotEnumerate(rootURL)
                }
                return
            }

            let parsed = parseBulkBuffer(buffer, count: Int(count))
            for item in parsed {
                try handle(
                    item,
                    dirFD: dirFD,
                    parentRelativePath: parentRelativePath,
                    insideIgnoredOrHidden: insideIgnoredOrHidden,
                    subdirs: &subdirs,
                    entries: &entries
                )
            }
        }

        if usedFallback {
            try scanFallback(
                dirFD: dirFD,
                parentRelativePath: parentRelativePath,
                insideIgnoredOrHidden: insideIgnoredOrHidden,
                subdirs: &subdirs,
                entries: &entries
            )
        }

        for subdir in subdirs {
            try Task.checkCancellation()
            let raw = subdir.name.withCStringPreservingErrno {
                Darwin.openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard let childFD = OwnedFD(taking: raw) else { continue }
            try scan(
                dirFD: childFD.rawValue,
                parentRelativePath: subdir.relativePath,
                insideIgnoredOrHidden: subdir.insideIgnored,
                buffer: &buffer,
                entries: &entries
            )
        }
    }

    private func handle(
        _ item: BulkItem,
        dirFD: Int32,
        parentRelativePath: String,
        insideIgnoredOrHidden: Bool,
        subdirs: inout [(name: String, relativePath: String, insideIgnored: Bool)],
        entries: inout [WorkspaceFileSnapshot.Entry]
    ) throws {
        try Task.checkCancellation()
        guard item.name != ".", item.name != ".." else { return }
        let relativePath = parentRelativePath.isEmpty ? item.name : "\(parentRelativePath)/\(item.name)"

        var kind = item.kind
        var identity = item.identity
        var modified = item.modified
        if let entryVisitHook {
            let entryURL = rootURL.appendingPathComponent(relativePath, isDirectory: kind == .directory)
            entryVisitHook(entryURL)
            try Task.checkCancellation()
            var refreshed = stat()
            let statusResult = item.name.withCStringPreservingErrno {
                Darwin.fstatat(dirFD, $0, &refreshed, AT_SYMLINK_NOFOLLOW)
            }
            guard statusResult == 0 else { return }
            kind = WorkspaceFileSystemItemKind(mode: refreshed.st_mode & S_IFMT)
            identity = DarwinFS.identity(from: refreshed)
            modified = Self.date(from: refreshed.st_mtimespec)
        } else if item.needsMountStat {
            var mounted = stat()
            if item.name.withCStringPreservingErrno({ Darwin.fstatat(dirFD, $0, &mounted, AT_SYMLINK_NOFOLLOW) }) == 0 {
                kind = WorkspaceFileSystemItemKind(mode: mounted.st_mode & S_IFMT)
                identity = DarwinFS.identity(from: mounted)
                modified = Self.date(from: mounted.st_mtimespec)
            }
        }

        let isDirectory = kind == .directory
        let retainedChain = pruning.isActive && pruning.isRetainedOrAncestor(relativePath)
        if item.isHidden, !retainedChain {
            return
        }
        if pruning.skipsEntry(
            named: item.name,
            relativePath: relativePath,
            isDirectory: isDirectory,
            insideIgnoredSubtree: insideIgnoredOrHidden
        ) {
            return
        }

        let expectation = WorkspaceItemMutationExpectation(identity: identity, kind: kind)
        entries.append(WorkspaceFileSnapshot.Entry(
            relativePath: relativePath,
            kind: Self.classify(name: item.name, isDirectory: isDirectory),
            identity: Self.identityString(from: expectation),
            contentModificationDate: modified,
            mutationExpectation: expectation
        ))

        if isDirectory, !isPackageDirectory(name: item.name, relativePath: relativePath) {
            let childInsideIgnored = insideIgnoredOrHidden
                || item.isHidden
                || WorkspaceIgnoredDirectories.contains(item.name)
            subdirs.append((item.name, relativePath, childInsideIgnored))
        }
    }

    private func parseBulkBuffer(_ buffer: [UInt8], count: Int) -> [BulkItem] {
        var items: [BulkItem] = []
        items.reserveCapacity(count)
        buffer.withUnsafeBytes { raw in
            var entryOffset = 0
            for _ in 0 ..< count {
                guard entryOffset + MemoryLayout<UInt32>.size <= raw.count else { break }
                let entryLength = Int(raw.loadUnaligned(fromByteOffset: entryOffset, as: UInt32.self))
                guard entryLength >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size,
                      entryOffset + entryLength <= raw.count
                else { break }
                defer { entryOffset += entryLength }

                var cursor = entryOffset + MemoryLayout<UInt32>.size
                let returned = raw.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
                cursor += MemoryLayout<attribute_set_t>.size
                let common = returned.commonattr

                if (common & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                    let entryError = raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                    cursor += MemoryLayout<UInt32>.size
                    if entryError != 0 { continue }
                }
                guard (common & attrgroup_t(ATTR_CMN_NAME)) != 0 else { continue }
                let nameRefOffset = cursor
                let nameRef = raw.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
                cursor += MemoryLayout<attrreference_t>.size
                let nameStart = nameRefOffset + Int(nameRef.attr_dataoffset)
                let nameLen = Int(nameRef.attr_length)
                guard nameStart >= entryOffset, nameLen > 0, nameStart + nameLen <= entryOffset + entryLength else {
                    continue
                }
                let rawNameBytes = UnsafeRawBufferPointer(rebasing: raw[nameStart ..< (nameStart + nameLen)])
                let trimmedLen = rawNameBytes.last == 0 ? nameLen - 1 : nameLen
                let name = String(decoding: rawNameBytes.prefix(trimmedLen), as: UTF8.self)

                var device = defaultDevice
                if (common & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                    device = DarwinFS.deviceID(raw.loadUnaligned(fromByteOffset: cursor, as: dev_t.self))
                    cursor += MemoryLayout<dev_t>.size
                }
                var kind: WorkspaceFileSystemItemKind = .other
                if (common & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                    let objType = raw.loadUnaligned(fromByteOffset: cursor, as: fsobj_type_t.self)
                    cursor += MemoryLayout<fsobj_type_t>.size
                    kind = switch Int32(objType) {
                    case Int32(VREG.rawValue): .regularFile
                    case Int32(VDIR.rawValue): .directory
                    case Int32(VLNK.rawValue): .symbolicLink
                    default: .other
                    }
                }
                var modified: Date?
                if (common & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                    let ts = raw.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
                    cursor += MemoryLayout<timespec>.size
                    modified = Self.date(from: ts)
                }
                var bsdFlags: UInt32 = 0
                if (common & attrgroup_t(ATTR_CMN_FLAGS)) != 0 {
                    bsdFlags = raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                    cursor += MemoryLayout<UInt32>.size
                }
                var inode: UInt64 = 0
                if (common & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                    inode = raw.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                    cursor += MemoryLayout<UInt64>.size
                }
                var isMountPoint = false
                if (returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS)) != 0 {
                    let mountStatus = raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                    isMountPoint = (mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT)) != 0
                }

                let isHidden = name.utf8.first == 0x2E || (bsdFlags & UInt32(UF_HIDDEN)) != 0
                let isFirmlink = (bsdFlags & UInt32(SF_FIRMLINK)) != 0
                items.append(BulkItem(
                    name: name,
                    kind: kind,
                    identity: WorkspaceFileSystemIdentity(device: device, inode: inode),
                    modified: modified,
                    isHidden: isHidden,
                    needsMountStat: isMountPoint || isFirmlink
                ))
            }
        }
        return items
    }

    private func scanFallback(
        dirFD: Int32,
        parentRelativePath: String,
        insideIgnoredOrHidden: Bool,
        subdirs: inout [(name: String, relativePath: String, insideIgnored: Bool)],
        entries: inout [WorkspaceFileSnapshot.Entry]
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
            var st = stat()
            guard name.withCStringPreservingErrno({ Darwin.fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                continue
            }
            let item = BulkItem(
                name: name,
                kind: WorkspaceFileSystemItemKind(mode: st.st_mode & S_IFMT),
                identity: DarwinFS.identity(from: st),
                modified: Self.date(from: st.st_mtimespec),
                isHidden: name.utf8.first == 0x2E || (st.st_flags & UInt32(UF_HIDDEN)) != 0,
                needsMountStat: false
            )
            try handle(
                item,
                dirFD: dirFD,
                parentRelativePath: parentRelativePath,
                insideIgnoredOrHidden: insideIgnoredOrHidden,
                subdirs: &subdirs,
                entries: &entries
            )
        }
    }

    private func isPackageDirectory(name: String, relativePath: String) -> Bool {
        guard let ext = Self.lowercasedExtension(of: name) else { return false }
        if Self.knownPackageExtensions.contains(ext) { return true }
        let url = rootURL.appendingPathComponent(relativePath, isDirectory: true)
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    private static func classify(name: String, isDirectory: Bool) -> WorkspaceFileKind {
        if isDirectory { return .directory }
        guard let ext = lowercasedExtension(of: name) else { return .other }
        if ext == "md" || ext == "markdown" { return .markdown }
        if ext == "mdx" { return .mdx }
        if imageExtensions.contains(ext) { return .image }
        return .other
    }

    private static func lowercasedExtension(of name: String) -> String? {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: 0x2E), dot != utf8.startIndex else { return nil }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return nil }
        return WorkspaceIgnoredDirectories.asciiLowercased(String(name[afterDot...]))
    }

    private static func date(from ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000)
    }

    private static func identityString(from expectation: WorkspaceItemMutationExpectation) -> String {
        let kind = switch expectation.kind {
        case .regularFile: "file"
        case .directory: "directory"
        case .symbolicLink: "symlink"
        case .other: "other"
        }
        return "fs:\(expectation.identity.device):\(expectation.identity.inode):\(kind)"
    }

    private static let imageExtensions: Set<String> = [
        "apng", "avif", "gif", "heic", "heif", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
    ]

    private static let knownPackageExtensions: Set<String> = [
        "app", "appex", "bundle", "doccarchive", "framework", "kext", "key", "mdimporter",
        "numbers", "pages", "pkg", "playground", "plugin", "prefpane", "qlgenerator",
        "rtfd", "saver", "scnassets", "wdgt", "xcassets", "xcodeproj", "xcworkspace",
    ]
}
