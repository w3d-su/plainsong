import Darwin

extension WorkspaceAnchoredFileSystem {
    /// The name the filesystem stores for the entry that a lookup of `leaf` in the parent
    /// reaches, read with `getattrlistat(ATTR_CMN_NAME, FSOPT_NOFOLLOW)`. `nil` when the lookup
    /// finds no entry.
    ///
    /// This proves a literal spelling where the parent permits lookup but refuses listing:
    /// `~/.Trash` refuses `readdir` to sandboxed apps (and to any app without Full Disk Access),
    /// and so does a single-file grant's parent. On APFS the attribute is the stored spelling,
    /// not the spelling looked up: a lookup of `post.md` or of the decomposed form of a
    /// precomposed name returns the entry's own bytes (measured on macOS 27, see
    /// `docs/decisions/2026-12-02-trash-proof-without-listing.md`).
    static func storedEntryName(
        parentDescriptor: Int32,
        leaf: String
    ) throws -> [UInt8]? {
        // Like `fstatat`, `getattrlistat` resolves every `/` in the name and a leading one
        // discards the parent descriptor.
        try requireSingleComponent(leaf)
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_NAME)
        // The reply is the returned-length word, one `attrreference_t`, then the NUL-terminated
        // UTF-8 name. The name region is MAXPATHLEN bytes, the size of `dirent.d_name`, so every
        // name a listing can return fits. NAME_MAX * 3 + 1 is too small: the returned length
        // pads the name to four bytes, and a name of NAME_MAX three-byte characters (765 bytes,
        // which APFS stores) reports 780.
        var reply = [UInt8](
            repeating: 0,
            count: storedNameHeaderSize + Int(MAXPATHLEN)
        )
        let result = reply.withUnsafeMutableBytes { buffer in
            leaf.withCStringPreservingErrno {
                Darwin.getattrlistat(
                    parentDescriptor,
                    $0,
                    &attributes,
                    buffer.baseAddress,
                    buffer.count,
                    UInt(FSOPT_NOFOLLOW)
                )
            }
        }
        guard result == 0 else {
            if errno == ENOENT {
                return nil
            }
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        guard let name = reply.withUnsafeBytes(storedName(inReply:)) else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        return name
    }

    private static var storedNameHeaderSize: Int {
        MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
    }

    /// The name bytes of an `ATTR_CMN_NAME` reply, or `nil` when the reply is malformed.
    private static func storedName(inReply bytes: UnsafeRawBufferPointer) -> [UInt8]? {
        let lengthSize = MemoryLayout<UInt32>.size
        guard bytes.count >= storedNameHeaderSize else { return nil }
        let returnedLength = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        guard returnedLength >= storedNameHeaderSize, returnedLength <= bytes.count else {
            return nil
        }
        // `attr_dataoffset` is relative to the reference itself.
        let dataOffset = bytes.loadUnaligned(fromByteOffset: lengthSize, as: Int32.self)
        let dataLength = bytes.loadUnaligned(
            fromByteOffset: lengthSize + MemoryLayout<Int32>.size,
            as: UInt32.self
        )
        guard dataOffset >= Int32(MemoryLayout<attrreference_t>.size), dataLength >= 2 else {
            return nil
        }
        let start = lengthSize + Int(dataOffset)
        let end = start + Int(dataLength)
        guard end <= returnedLength, bytes[end - 1] == 0 else {
            return nil
        }
        let name = Array(bytes[start ..< end - 1])
        return name.contains(0) ? nil : name
    }
}
