import Darwin
import Darwin.membership // swiftlint:disable:this duplicate_imports
import Foundation

extension WorkspaceAnchoredFileSystem {
    /// The staging file's create mode. A replacement starts owner-only and receives the
    /// replaced file's rwx bits before publication, so it is never briefly more permissive
    /// than the original. A new file is created `0666` for the kernel to apply the umask, as
    /// any other app's new document is; it used to keep the `0600` staging mode for good.
    static func stagingCreationMode(for target: WriteTarget) -> mode_t {
        switch target {
        case .existing: mode_t(S_IRUSR | S_IWUSR)
        case .missing: mode_t(0o666)
        }
    }

    /// Carries the replaced file's own metadata onto the prepared inode before the swap
    /// publishes it: extended attributes (Finder tags, `com.apple.FinderInfo` colors,
    /// `kMDItemWhereFroms`, quarantine), the extended ACL and the creation date. Without
    /// this a save, autosave included, silently dropped all of them, because publication
    /// replaces the inode.
    ///
    /// Every step is best effort: the bytes are what a save promises, so a metadata copy
    /// the volume or the sandbox refuses never fails the write. Attributes the system owns
    /// for each inode (`com.apple.macl`, `com.apple.provenance`, compression and the
    /// `com.apple.system.` namespace) are not copied. Hard links cannot be kept by any
    /// rename-based publication; the other names keep the displaced inode.
    static func copyPreservedMetadata(from source: Int32, to destination: Int32) {
        copyExtendedAttributes(from: source, to: destination)
        copyExtendedACL(from: source, to: destination)
        copyCreationDate(from: source, to: destination)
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
        guard let acl = acl_get_fd_np(source, ACL_TYPE_EXTENDED) else {
            // Darwin reports ENOENT for a file without an ACL.
            if errno == ENOENT { removeInheritedACL(from: destination) }
            return
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        _ = acl_set_fd_np(destination, acl, ACL_TYPE_EXTENDED)
    }

    /// The prepared file may have inherited entries from the folder that the replaced file never
    /// had. They do not belong on the saved file, and one that denies `delete` refuses the swap.
    private static func removeInheritedACL(from destination: Int32) {
        guard let inherited = acl_get_fd_np(destination, ACL_TYPE_EXTENDED) else { return }
        acl_free(UnsafeMutableRawPointer(inherited))
        guard let security = filesec_init() else { return }
        defer { filesec_free(security) }
        // `_FILESEC_REMOVE_ACL`, as `chmod -N` passes it. Swift does not import the macro.
        guard filesec_set_property(security, FILESEC_ACL, UnsafeRawPointer(bitPattern: 1)) == 0 else { return }
        _ = fchmodx_np(destination, security)
    }

    /// Lets this user rename and unlink the writer's own temporary file. Its copied or inherited
    /// ACL, or the folder's, can deny that, and a refused write would then leave the file behind.
    /// The grant goes first because the first matching entry decides, and an entry on the file
    /// outranks the folder's `delete_child`. The other entries stay, so a file that cannot be
    /// removed for another reason is as restricted as before. Best effort: the removal itself
    /// reports a failure.
    static func grantRemoval(ofTemporaryFile descriptor: Int32) {
        var user = [UInt8](repeating: 0, count: MemoryLayout<uuid_t>.size)
        guard mbr_uid_to_uuid(geteuid(), &user) == 0 else { return }
        var acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) ?? acl_init(1)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        var entry: acl_entry_t?
        var permissions: acl_permset_t?
        guard acl != nil,
              acl_create_entry_np(&acl, &entry, ACL_FIRST_ENTRY.rawValue) == 0,
              acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0,
              acl_set_qualifier(entry, user) == 0,
              acl_get_permset(entry, &permissions) == 0,
              acl_add_perm(permissions, ACL_DELETE) == 0
        else { return }
        _ = acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED)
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
