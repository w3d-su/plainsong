import Darwin
import Foundation

extension DarwinFS {
    static func parseAttrReference(
        _ bytes: UnsafeRawBufferPointer, refOffset: Int, headerSize: Int, requireSlash: Bool
    ) -> [UInt8]? {
        guard bytes.count >= headerSize else { return nil }
        let retLen = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        guard retLen >= headerSize, retLen <= bytes.count else { return nil }
        let dataOff = Int(bytes.loadUnaligned(fromByteOffset: refOffset, as: Int32.self))
        let dataLen = Int(bytes.loadUnaligned(fromByteOffset: refOffset + 4, as: UInt32.self))
        let start = refOffset + dataOff
        guard dataOff >= MemoryLayout<attrreference_t>.size, dataLen >= 2,
              start >= headerSize, start <= retLen, dataLen <= retLen - start
        else { return nil }
        let slice = bytes[start ..< start + dataLen]
        guard slice.last == 0, !slice.dropLast().contains(0), !requireSlash || slice.first == 0x2F else { return nil }
        return Array(slice.dropLast())
    }

    struct PathAttributes: Equatable {
        let path: [UInt8]
        let identity: WorkspaceFileSystemIdentity
        let isDirectory: Bool

        static func parse(_ reply: UnsafeRawBufferPointer) -> PathAttributes? {
            let devOff = 4
            let typeOff = devOff + MemoryLayout<dev_t>.size
            let idOff = typeOff + MemoryLayout<fsobj_type_t>.size
            let refOff = idOff + 8
            let header = refOff + MemoryLayout<attrreference_t>.size
            guard let path = parseAttrReference(reply, refOffset: refOff, headerSize: header, requireSlash: true) else {
                return nil
            }
            return PathAttributes(
                path: path,
                identity: .init(
                    device: deviceID(reply.loadUnaligned(fromByteOffset: devOff, as: dev_t.self)),
                    inode: reply.loadUnaligned(fromByteOffset: idOff, as: UInt64.self)
                ),
                isDirectory: reply
                    .loadUnaligned(fromByteOffset: typeOff, as: fsobj_type_t.self) == fsobj_type_t(VDIR.rawValue)
            )
        }
    }

    static func makeAttrList(common: attrgroup_t = 0, vol: attrgroup_t = 0) -> attrlist {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = common
        attrs.volattr = vol
        return attrs
    }

    static func isAPFS(_ fd: Int32) -> Bool {
        var fs = statfs()
        guard Darwin.fstatfs(fd, &fs) == 0 else { return false }
        return withUnsafeBytes(of: &fs.f_fstypename) { $0.starts(with: Array("apfs\0".utf8)) }
    }

    /// Reads the entry name attribute (`ATTR_CMN_NAME`) in O(1) without directory listing.
    static func storedEntryName(parentDescriptor: Int32, leaf: String) throws -> [UInt8]? {
        try WorkspaceAnchoredFileSystem.requireSingleComponent(leaf)
        var attrs = makeAttrList(common: attrgroup_t(ATTR_CMN_NAME))
        let header = 4 + MemoryLayout<attrreference_t>.size
        var reply = [UInt8](repeating: 0, count: header + Int(MAXPATHLEN))
        let res = reply.withUnsafeMutableBytes { buf in
            leaf.withCStringPreservingErrno {
                Darwin.getattrlistat(parentDescriptor, $0, &attrs, buf.baseAddress, buf.count, UInt(FSOPT_NOFOLLOW))
            }
        }
        guard res == 0 else {
            if errno == ENOENT { return nil }
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        guard let name = reply.withUnsafeBytes({ parseAttrReference(
            $0,
            refOffset: 4,
            headerSize: header,
            requireSlash: false
        ) })
        else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return name
    }

    static func descriptorReportedPath(_ fd: Int32) -> Data? {
        let header = 4 + MemoryLayout<attrreference_t>.size
        guard let buf = readFAttrList(fd, common: attrgroup_t(ATTR_CMN_FULLPATH), size: Int(MAXPATHLEN) + 32)
        else { return nil }
        return buf.withUnsafeBytes { parseAttrReference($0, refOffset: 4, headerSize: header, requireSlash: true) }
            .map { Data($0) }
    }

    /// Whether the Finder flags of a folder mark it as a package.
    static func hasBundleBit(_ fd: Int32) -> Bool {
        let reply = readFAttrList(fd, common: attrgroup_t(ATTR_CMN_FNDRINFO), size: 4 + 32)
        // The flags are 8 bytes into the info, high byte first, and `kHasBundle` is 0x2000.
        return reply.map { $0[4 + 8] & 0x20 != 0 } ?? false
    }

    static func volumeWriteCapabilities(descriptor fd: Int32) -> WorkspaceAnchoredFileSystem.VolumeWriteCapabilities? {
        var fs = statfs()
        let replySize = 4 + MemoryLayout<vol_capabilities_attr_t>.size
        let vol = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        guard Darwin.fstatfs(fd, &fs) == 0, let reply = readFAttrList(fd, vol: vol, size: replySize) else { return nil }
        return reply.withUnsafeBytes { bytes in
            guard Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) >= replySize else { return nil }
            let idx = Int(VOL_CAPABILITIES_INTERFACES) * 4
            let caps = bytes.loadUnaligned(fromByteOffset: 4 + idx, as: UInt32.self)
            let valid = bytes.loadUnaligned(
                fromByteOffset: 4 + MemoryLayout<vol_capabilities_set_t>.size + idx,
                as: UInt32.self
            )
            let has: (Int32) -> Bool = {
                let mask = UInt32($0)
                return valid & mask != 0 && caps & mask != 0
            }
            return .init(
                isReadOnly: fs.f_flags & UInt32(MNT_RDONLY) != 0,
                exclusiveRename: has(VOL_CAP_INT_RENAME_EXCL), swapRename: has(VOL_CAP_INT_RENAME_SWAP)
            )
        }
    }

    /// The mode of a staging file that will replace another file.
    static let replacementStagingMode = mode_t(S_IRUSR | S_IWUSR)

    /// On this newly created, exclusive inode any ACL came from the staging directory. Drop
    /// inherited grants and denials before writing bytes. The umask may also have removed owner
    /// write access, which is needed to set extended attributes.
    static func prepareReplacementStaging(_ fd: Int32) {
        if let empty = acl_init(0) {
            defer { acl_free(UnsafeMutableRawPointer(empty)) }
            _ = acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED)
        }
        // Best effort here. Applying the original's final mode remains mandatory.
        _ = Darwin.fchmod(fd, replacementStagingMode)
    }

    /// Copies what a save must keep besides the bytes and the mode. Every step is best effort.
    /// The original's ACL and final mode can deny attribute writes, so the list comes last here
    /// and the caller sets the mode after it.
    static func copyPreservedMetadata(from src: Int32, to dst: Int32) {
        copyExtendedAttributes(from: src, to: dst)
        if let flags = fstat(src)?.st_flags, flags & UInt32(UF_HIDDEN) != 0 {
            _ = Darwin.fchflags(dst, UInt32(UF_HIDDEN))
        }
        copyCreationDate(from: src, to: dst)
        copyExtendedACL(from: src, to: dst)
    }

    private static func copyExtendedACL(from src: Int32, to dst: Int32) {
        // Also restore an absent ACL in case the initial clear failed or the ACL changed.
        guard let list = acl_get_fd_np(src, ACL_TYPE_EXTENDED) ?? (errno == ENOENT ? acl_init(0) : nil)
        else { return }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        _ = acl_set_fd_np(dst, list, ACL_TYPE_EXTENDED)
    }

    private static func copyCreationDate(from src: Int32, to dst: Int32) {
        var attrs = makeAttrList(common: attrgroup_t(ATTR_CMN_CRTIME))
        guard let buf = readFAttrList(src, common: attrgroup_t(ATTR_CMN_CRTIME), size: 4 + MemoryLayout<timespec>.size),
              Int(buf.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) >= buf.count
        else { return }
        var crtime = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: timespec.self) }
        _ = withUnsafeMutablePointer(to: &crtime) {
            Darwin.fsetattrlist(dst, &attrs, $0, MemoryLayout<timespec>.size, 0)
        }
    }

    static func isPreservedExtendedAttribute(_ name: String) -> Bool {
        !(name == "com.apple.macl" || name == "com.apple.provenance"
            || name == "com.apple.decmpfs" || name.hasPrefix("com.apple.system."))
    }

    private static func readFAttrList(_ fd: Int32, common: attrgroup_t = 0, vol: attrgroup_t = 0,
                                      size: Int) -> [UInt8]?
    {
        var attrs = makeAttrList(common: common, vol: vol)
        var buf = [UInt8](repeating: 0, count: size)
        return buf
            .withUnsafeMutableBytes { Darwin.fgetattrlist(fd, &attrs, $0.baseAddress, $0.count, 0) } == 0 ? buf : nil
    }

    private static func copyExtendedAttributes(from src: Int32, to dst: Int32) {
        var nameBuf: [CChar] = []
        var listed = 0
        for _ in 0 ..< 3 {
            let size = Darwin.flistxattr(src, nil, 0, 0)
            guard size > 0 else { return }
            nameBuf = [CChar](repeating: 0, count: size)
            listed = Darwin.flistxattr(src, &nameBuf, size, 0)
            if listed >= 0 { break }
            guard errno == ERANGE else { return }
        }
        guard listed > 0 else { return }
        nameBuf.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { return }
            var start = 0
            for idx in 0 ..< listed where raw[idx] == 0 {
                let name = String(cString: base.advanced(by: start))
                start = idx + 1
                if !name.isEmpty, isPreservedExtendedAttribute(name) { copySingleXattr(name, from: src, to: dst) }
            }
        }
    }

    private static func copySingleXattr(_ name: String, from src: Int32, to dst: Int32) {
        for _ in 0 ..< 3 {
            let size = name.withCStringPreservingErrno { Darwin.fgetxattr(src, $0, nil, 0, 0, 0) }
            guard size >= 0 else { return }
            var val = [UInt8](repeating: 0, count: max(size, 1))
            let got = name.withCStringPreservingErrno { Darwin.fgetxattr(src, $0, &val, size, 0, 0) }
            if got < 0, errno == ERANGE { continue }
            if got == size { _ = name.withCStringPreservingErrno { Darwin.fsetxattr(dst, $0, val, size, 0, 0) } }
            return
        }
    }
}
