import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    private static let replacementStagingMode = mode_t(S_IRUSR | S_IWUSR)

    /// Only new documents keep the mode assigned by the kernel after applying the umask.
    static func stagingCreationMode(for target: WriteTarget) -> mode_t {
        switch target {
        case .existing: replacementStagingMode
        case .missing: mode_t(0o666)
        }
    }

    /// On this newly created, exclusive inode any ACL came from the staging directory.
    /// Drop inherited grants and denials before writing bytes. The umask may also have
    /// removed owner write access, which is needed to set extended attributes.
    static func prepareStagingPermissions(on descriptor: Int32, for target: WriteTarget) {
        guard case .existing = target else { return }
        if let empty = acl_init(0) {
            defer { acl_free(UnsafeMutableRawPointer(empty)) }
            _ = acl_set_fd_np(descriptor, empty, ACL_TYPE_EXTENDED)
        }
        // Best effort here. Applying the original's final mode remains mandatory.
        _ = Darwin.fchmod(descriptor, replacementStagingMode)
    }

    /// Carries the replaced file's own metadata onto the prepared inode before the swap
    /// publishes it: extended attributes (Finder tags, `com.apple.FinderInfo` colors,
    /// `kMDItemWhereFroms`, quarantine), the extended ACL, the hidden flag and the creation
    /// date. Without this a save, autosave included, silently dropped all of them, because
    /// publication replaces the inode. The original's ACL and final mode can deny attribute
    /// writes, so install both last.
    ///
    /// Every step is best effort: the bytes are what a save promises, so a metadata copy
    /// the volume or the sandbox refuses never fails the write. Attributes the system owns
    /// for each inode (`com.apple.macl`, `com.apple.provenance`, compression and the
    /// `com.apple.system.` namespace) are not copied. Hard links cannot be kept by any
    /// rename-based publication; the other names keep the displaced inode.
    static func copyPreservedMetadata(from source: Int32, to destination: Int32) {
        copyExtendedAttributes(from: source, to: destination)
        copyHiddenFlag(from: source, to: destination)
        copyCreationDate(from: source, to: destination)
        copyExtendedACL(from: source, to: destination)
    }

    static func isPreservedExtendedAttribute(_ name: String) -> Bool {
        !(name == "com.apple.macl"
            || name == "com.apple.provenance"
            || name == "com.apple.decmpfs"
            || name.hasPrefix("com.apple.system."))
    }

    private static func copyExtendedAttributes(from source: Int32, to destination: Int32) {
        let listSize = Darwin.flistxattr(source, nil, 0, 0)
        guard listSize > 0 else { return }
        var nameBuffer = [CChar](repeating: 0, count: listSize)
        let listed = Darwin.flistxattr(source, &nameBuffer, listSize, 0)
        guard listed > 0 else { return }

        var start = 0
        for index in 0 ..< listed where nameBuffer[index] == 0 {
            let name = String(cString: Array(nameBuffer[start ... index]))
            start = index + 1
            guard !name.isEmpty, isPreservedExtendedAttribute(name) else { continue }
            copyExtendedAttribute(named: name, from: source, to: destination)
        }
    }

    private static func copyExtendedAttribute(named name: String, from source: Int32, to destination: Int32) {
        let size = Darwin.fgetxattr(source, name, nil, 0, 0, 0)
        guard size >= 0 else { return }
        var value = [UInt8](repeating: 0, count: max(size, 1))
        let read = Darwin.fgetxattr(source, name, &value, size, 0, 0)
        guard read == size else { return }
        _ = Darwin.fsetxattr(destination, name, value, size, 0, 0)
    }

    private static func copyExtendedACL(from source: Int32, to destination: Int32) {
        // Also restore an absent ACL in case the initial clear failed or the ACL changed.
        guard let acl = acl_get_fd_np(source, ACL_TYPE_EXTENDED) ?? (errno == ENOENT ? acl_init(0) : nil)
        else { return }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        _ = acl_set_fd_np(destination, acl, ACL_TYPE_EXTENDED)
    }

    private static func copyHiddenFlag(from source: Int32, to destination: Int32) {
        var status = stat()
        guard Darwin.fstat(source, &status) == 0, status.st_flags & UInt32(UF_HIDDEN) != 0 else { return }
        _ = Darwin.fchflags(destination, UInt32(UF_HIDDEN))
    }

    private static func copyCreationDate(from source: Int32, to destination: Int32) {
        var attributes = attrlist()
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)

        // The returned buffer is a 32-bit length followed by the timespec, packed on a
        // 4-byte boundary, so the timespec is read unaligned.
        let lengthSize = MemoryLayout<UInt32>.size
        var buffer = [UInt8](repeating: 0, count: lengthSize + MemoryLayout<timespec>.size)
        let read = buffer.withUnsafeMutableBytes {
            Darwin.fgetattrlist(source, &attributes, $0.baseAddress, $0.count, 0)
        }
        // The leading length says how much the volume returned; a short reply has no timespec.
        let returnedLength = buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard read == 0, Int(returnedLength) >= buffer.count else { return }
        var creationTime = buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: lengthSize, as: timespec.self)
        }
        _ = withUnsafeMutablePointer(to: &creationTime) {
            Darwin.fsetattrlist(destination, &attributes, $0, MemoryLayout<timespec>.size, 0)
        }
    }
}
