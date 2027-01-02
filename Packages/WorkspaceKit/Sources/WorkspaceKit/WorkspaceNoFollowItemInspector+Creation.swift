import Darwin
import Darwin.membership // swiftlint:disable:this duplicate_imports

extension WorkspaceNoFollowItemInspector {
    /// App checks before journaling. The creator checks again on the anchored staging parent
    /// because the permissions may have changed since planning.
    static func requireStagingAccess(
        _ kind: WorkspaceFileSystemItemKind,
        at destination: WorkspaceFileSystemLocation,
        rootDescriptor: Int32
    ) throws {
        // renameatx_np receives this entire UTF-8 string, including separators and a final NUL.
        guard destination.relativePath.utf8.count < Int(PATH_MAX) else {
            throw WorkspaceFileOperationError.pathTooLong
        }
        guard canAdd(kind, to: rootDescriptor) else {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        let canRemoveChild = faccessat(rootDescriptor, ".", _RMFILE_OK, 0) == 0
        if canRemoveChild, kind != .directory { return }

        guard let acl = acl_get_fd_np(rootDescriptor, ACL_TYPE_EXTENDED) else {
            // Darwin reports ENOENT for a descriptor with no extended ACL.
            let error = errno
            if canRemoveChild, error == ENOENT || error == ENOTSUP || error == EOPNOTSUPP { return }
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }

        // A grant on the staged item itself can authorize removal even without delete_child.
        let inherit = kind == .directory ? ACL_ENTRY_DIRECTORY_INHERIT : ACL_ENTRY_FILE_INHERIT
        if !canRemoveChild, try inheritedPermission(ACL_DELETE, for: inherit, in: acl, parent: rootDescriptor) != true {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        // The clone is reopened O_RDONLY and enumerated to prove it is still empty.
        if kind == .directory, try inheritedPermission(
            ACL_LIST_DIRECTORY,
            for: inherit,
            in: acl,
            parent: rootDescriptor
        ) == false {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
    }

    /// An access list can allow files and deny folders, or the reverse. W_OK asks for both.
    static func canAdd(_ kind: WorkspaceFileSystemItemKind, to directory: Int32) -> Bool {
        let addsItem = kind == .directory ? _APPEND_OK : _WRITE_OK
        return faccessat(directory, ".", addsItem | _EXECUTE_OK, 0) == 0
    }

    /// The first matching entry decides each right. An inherit-only entry still applies to the
    /// new child. With no match, the clone's owner can list it but has no explicit delete grant.
    private static func inheritedPermission(
        _ permission: acl_perm_t,
        for inheritance: acl_flag_t,
        in acl: acl_t,
        parent: Int32
    ) throws -> Bool? {
        var index: Int32 = 0
        var entry: acl_entry_t?
        // Darwin accepts an entry index and signals the end of this ACL with EINVAL.
        while acl_get_entry(acl, index, &entry) == 0, let entry {
            index += 1
            var flags: acl_flagset_t?
            var permissions: acl_permset_t?
            guard acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flags) == 0,
                  acl_get_permset(entry, &permissions) == 0, let flags, let permissions
            else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
            let inherits = acl_get_flag_np(flags, inheritance)
            let coversRight = acl_get_perm_np(permissions, permission)
            guard inherits >= 0, coversRight >= 0 else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
            guard inherits == 1, coversRight == 1, try appliesToCurrentUser(entry, parent: parent) else { continue }
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0 else {
                throw WorkspaceAnchoredFileSystemError.writeNotPermitted
            }
            return tag == ACL_EXTENDED_ALLOW
        }
        guard errno == EINVAL else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        return nil
    }

    private static func appliesToCurrentUser(_ entry: acl_entry_t, parent: Int32) throws -> Bool {
        guard let qualifier = acl_get_qualifier(entry) else {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        defer { acl_free(qualifier) }
        let principal = qualifier.assumingMemoryBound(to: UInt8.self)
        var identifier: id_t = 0
        var type: Int32 = 0
        let lookup = mbr_uuid_to_id(principal, &identifier, &type)
        // A deleted account, or one of another Mac, keeps its entries. The kernel skips them too.
        if lookup == ENOENT { return false }
        guard lookup == 0 else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        if type == ID_TYPE_UID { return identifier == geteuid() }
        guard type == ID_TYPE_GID else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        // The well-known groups owner (gid 10) and everyone (gid 12) have no members to look up.
        // This user will own the new item.
        if identifier == 10 || identifier == 12 { return true }
        // The group entry (gid 16) means the group of the child. Both a new file and a
        // CLONE_NOOWNERCOPY folder inherit it from the directory used for staging.
        if identifier == 16 {
            var status = stat()
            guard Darwin.fstat(parent, &status) == 0 else {
                throw WorkspaceAnchoredFileSystemError.writeNotPermitted
            }
            if status.st_gid == getegid() { return true }
            var group = [UInt8](repeating: 0, count: MemoryLayout<uuid_t>.size)
            guard mbr_gid_to_uuid(status.st_gid, &group) == 0 else {
                throw WorkspaceAnchoredFileSystemError.writeNotPermitted
            }
            return try belongsToGroup(group)
        }
        if identifier == getegid() { return true }
        return try belongsToGroup(UnsafePointer(principal))
    }

    private static func belongsToGroup(_ principal: UnsafePointer<UInt8>) throws -> Bool {
        var user = [UInt8](repeating: 0, count: MemoryLayout<uuid_t>.size)
        var member: Int32 = 0
        guard mbr_uid_to_uuid(geteuid(), &user) == 0,
              mbr_check_membership(user, principal, &member) == 0
        else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        return member != 0
    }
}
