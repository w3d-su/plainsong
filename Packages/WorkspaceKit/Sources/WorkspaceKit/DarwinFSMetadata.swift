import Darwin
import Foundation

extension DarwinFS {
    /// Parses a trailing NUL-terminated `attrreference_t` string payload from a `getattrlist*` reply.
    static func parseAttrReference(
        _ bytes: UnsafeRawBufferPointer, referenceOffset: Int, headerSize: Int, requireLeadingSlash: Bool
    ) -> [UInt8]? {
        guard bytes.count >= headerSize else { return nil }
        let returnedLength = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        guard returnedLength >= headerSize, returnedLength <= bytes.count else { return nil }
        let dataOffset = Int(bytes.loadUnaligned(fromByteOffset: referenceOffset, as: Int32.self))
        let dataLength = Int(bytes.loadUnaligned(
            fromByteOffset: referenceOffset + MemoryLayout<Int32>.size, as: UInt32.self
        ))
        let start = referenceOffset + dataOffset
        guard dataOffset >= MemoryLayout<attrreference_t>.size, dataLength >= 2,
              start >= headerSize, start <= returnedLength, dataLength <= returnedLength - start
        else { return nil }
        let slice = bytes[start ..< start + dataLength]
        guard slice.last == 0, !slice.dropLast().contains(0), !requireLeadingSlash || slice.first == 0x2F else {
            return nil
        }
        return Array(slice.dropLast())
    }

    struct PathAttributes: Equatable {
        let path: [UInt8]
        let identity: WorkspaceFileSystemIdentity
        let isDirectory: Bool

        static func parse(_ reply: UnsafeRawBufferPointer) -> PathAttributes? {
            let devOff = MemoryLayout<UInt32>.size
            let typeOff = devOff + MemoryLayout<dev_t>.size
            let idOff = typeOff + MemoryLayout<fsobj_type_t>.size
            let refOff = idOff + MemoryLayout<UInt64>.size
            let headerSize = refOff + MemoryLayout<attrreference_t>.size
            guard let path = parseAttrReference(
                reply, referenceOffset: refOff, headerSize: headerSize, requireLeadingSlash: true
            ) else { return nil }
            return PathAttributes(
                path: path,
                identity: WorkspaceFileSystemIdentity(
                    device: deviceID(reply.loadUnaligned(fromByteOffset: devOff, as: dev_t.self)),
                    inode: reply.loadUnaligned(fromByteOffset: idOff, as: UInt64.self)
                ),
                isDirectory: reply.loadUnaligned(fromByteOffset: typeOff, as: fsobj_type_t.self)
                    == fsobj_type_t(VDIR.rawValue)
            )
        }
    }

    /// Reads the stored entry name (`ATTR_CMN_NAME`) in O(1) without directory listing.
    static func storedEntryName(parentDescriptor: Int32, leaf: String) throws -> [UInt8]? {
        try WorkspaceAnchoredFileSystem.requireSingleComponent(leaf)
        var attrs = makeAttrList(common: attrgroup_t(ATTR_CMN_NAME))
        let headerSize = MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
        var reply = [UInt8](repeating: 0, count: headerSize + Int(MAXPATHLEN))
        let res = reply.withUnsafeMutableBytes { buf in
            leaf.withCStringPreservingErrno {
                Darwin.getattrlistat(parentDescriptor, $0, &attrs, buf.baseAddress, buf.count, UInt(FSOPT_NOFOLLOW))
            }
        }
        guard res == 0 else {
            if errno == ENOENT { return nil }
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        guard let name = reply.withUnsafeBytes({
            parseAttrReference(
                $0,
                referenceOffset: MemoryLayout<UInt32>.size,
                headerSize: headerSize,
                requireLeadingSlash: false
            )
        }) else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return name
    }

    static func descriptorReportedPath(_ descriptor: Int32) -> Data? {
        let headerSize = MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
        guard let buf = readFAttrList(descriptor, common: attrgroup_t(ATTR_CMN_FULLPATH), size: Int(MAXPATHLEN) + 32)
        else {
            return nil
        }
        return buf.withUnsafeBytes {
            parseAttrReference(
                $0,
                referenceOffset: MemoryLayout<UInt32>.size,
                headerSize: headerSize,
                requireLeadingSlash: true
            )
        }.map(Data.init)
    }

    static func volumeWriteCapabilities(descriptor: Int32) -> WorkspaceAnchoredFileSystem.VolumeWriteCapabilities? {
        var fs = statfs()
        let lenSize = MemoryLayout<UInt32>.size
        let replySize = lenSize + MemoryLayout<vol_capabilities_attr_t>.size
        guard Darwin.fstatfs(descriptor, &fs) == 0,
              let reply = readFAttrList(
                  descriptor,
                  vol: attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES),
                  size: replySize
              )
        else { return nil }
        return reply.withUnsafeBytes { bytes in
            guard Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) >= replySize else { return nil }
            let idx = Int(VOL_CAPABILITIES_INTERFACES) * MemoryLayout<UInt32>.size
            let caps = bytes.loadUnaligned(fromByteOffset: lenSize + idx, as: UInt32.self)
            let valid = bytes.loadUnaligned(
                fromByteOffset: lenSize + MemoryLayout<vol_capabilities_set_t>.size + idx, as: UInt32.self
            )
            let has: (Int32) -> Bool = { let mask = UInt32($0); return valid & mask != 0 && caps & mask != 0 }
            return WorkspaceAnchoredFileSystem.VolumeWriteCapabilities(
                isReadOnly: fs.f_flags & UInt32(MNT_RDONLY) != 0,
                exclusiveRename: has(VOL_CAP_INT_RENAME_EXCL), swapRename: has(VOL_CAP_INT_RENAME_SWAP)
            )
        }
    }

    /// Best-effort copy of xattrs (with `ERANGE` retry), extended ACL, and creation time.
    static func copyPreservedMetadata(from source: Int32, to destination: Int32) {
        copyExtendedAttributes(from: source, to: destination)
        if let acl = acl_get_fd_np(source, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            _ = acl_set_fd_np(destination, acl, ACL_TYPE_EXTENDED)
        }
        let lenSize = MemoryLayout<UInt32>.size
        var attrs = makeAttrList(common: attrgroup_t(ATTR_CMN_CRTIME))
        guard let buf = readFAttrList(
                  source,
                  common: attrgroup_t(ATTR_CMN_CRTIME),
                  size: lenSize + MemoryLayout<timespec>.size
              ),
              Int(buf.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) >= buf.count
        else { return }
        var crtime = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: lenSize, as: timespec.self) }
        _ = withUnsafeMutablePointer(to: &crtime) {
            Darwin.fsetattrlist(destination, &attrs, $0, MemoryLayout<timespec>.size, 0)
        }
    }

    static func isPreservedExtendedAttribute(_ name: String) -> Bool {
        !(name == "com.apple.macl" || name == "com.apple.provenance"
            || name == "com.apple.decmpfs" || name.hasPrefix("com.apple.system."))
    }

    private static func makeAttrList(common: attrgroup_t = 0, vol: attrgroup_t = 0) -> attrlist {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = common
        attrs.volattr = vol
        return attrs
    }

    private static func readFAttrList(_ fd: Int32, common: attrgroup_t = 0, vol: attrgroup_t = 0,
                                      size: Int) -> [UInt8]?
    {
        var attrs = makeAttrList(common: common, vol: vol)
        var buf = [UInt8](repeating: 0, count: size)
        guard buf.withUnsafeMutableBytes({ Darwin.fgetattrlist(fd, &attrs, $0.baseAddress, $0.count, 0) }) == 0 else {
            return nil
        }
        return buf
    }

    private static func copyExtendedAttributes(from source: Int32, to destination: Int32) {
        var nameBuf: [CChar] = []
        var listed = 0
        for _ in 0 ..< 3 {
            let size = Darwin.flistxattr(source, nil, 0, 0)
            guard size > 0 else { return }
            nameBuf = [CChar](repeating: 0, count: size)
            listed = Darwin.flistxattr(source, &nameBuf, size, 0)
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
                if !name.isEmpty, isPreservedExtendedAttribute(name) { copySingleXattr(
                    name,
                    from: source,
                    to: destination
                ) }
            }
        }
    }

    private static func copySingleXattr(_ name: String, from source: Int32, to destination: Int32) {
        for _ in 0 ..< 3 {
            let size = name.withCStringPreservingErrno { Darwin.fgetxattr(source, $0, nil, 0, 0, 0) }
            guard size >= 0 else { return }
            var value = [UInt8](repeating: 0, count: max(size, 1))
            let got = name.withCStringPreservingErrno { Darwin.fgetxattr(source, $0, &value, size, 0, 0) }
            if got < 0, errno == ERANGE { continue }
            if got ==
                size { _ = name.withCStringPreservingErrno { Darwin.fsetxattr(destination, $0, value, size, 0, 0) } }
            return
        }
    }
}
