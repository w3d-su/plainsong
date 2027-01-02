import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// What a folder says about a new item before anything is staged for it.
final class WorkspaceItemCreationRefusalTests: XCTestCase {
    func testStagingNeedsRemovalAtTheRootEvenForANestedDestination() throws {
        let nested = try makeLocation()
        let root = nested.rootURL
        try setAccessList(["group::everyone::deny:delete_child"], on: root)
        defer { _ = try? chmod(["-N"], root) }

        let direct = try nested.rootAuthority.location(relativePath: "new.md")
        for location in [direct, nested] {
            for kind in [WorkspaceFileSystemItemKind.regularFile, .directory] {
                XCTAssertEqual(refusal(of: kind, at: location), .writeNotPermitted)
                try assertNotStaged(kind, at: location, reason: .unreadable)
            }
        }
    }

    func testAnInheritedDeleteGrantCanAuthorizeJustOneKindOfStagedItem() throws {
        for kind in [WorkspaceFileSystemItemKind.regularFile, .directory] {
            let location = try makeLocation()
            let root = location.rootURL
            let inheritance = kind == .directory ? "directory_inherit" : "file_inherit"
            try setAccessList([
                "group::everyone::deny:delete_child",
                "group::everyone::allow,\(inheritance),only_inherit:delete",
            ], on: root)
            defer { _ = try? chmod(["-N"], root) }

            let other: WorkspaceFileSystemItemKind = kind == .directory ? .regularFile : .directory
            XCTAssertEqual(refusal(of: other, at: location), .writeNotPermitted)
            try assertPublished(kind, at: location)
        }
    }

    func testInheritedListDenialRefusesOnlyTheCloneBeforeItExists() throws {
        let location = try makeLocation()
        let root = location.rootURL
        try setAccessList(["group::everyone::deny,directory_inherit,only_inherit:read"], on: root)
        defer { _ = try? chmod(["-N"], root) }

        XCTAssertEqual(refusal(of: .directory, at: location), .writeNotPermitted)
        try assertNotStaged(.directory, at: location, reason: .unreadable)
        try assertPublished(.regularFile, at: location)
    }

    func testFirstMatchingInheritedListEntryAllowsTheClone() throws {
        let location = try makeLocation()
        let root = location.rootURL
        let otherUser = geteuid() == 0 ? 1 : 0
        try setAccessList([
            "user:::\(otherUser):deny,directory_inherit,only_inherit:read",
            "user:::\(geteuid()):allow,directory_inherit,only_inherit:read",
            "group::everyone::deny,directory_inherit,only_inherit:read",
        ], on: root)
        defer { _ = try? chmod(["-N"], root) }

        try assertPublished(.directory, at: location)
    }

    /// An entry stays behind when its account is deleted or the disk moves to another Mac.
    func testEntriesOfAnUnknownAccountApplyToNobody() throws {
        let unknown = "user:\(UUID().uuidString):::"
        for rule in ["allow", "deny"] {
            let location = try makeLocation()
            let root = location.rootURL
            let entry = "\(unknown)\(rule),file_inherit,directory_inherit:read,delete"
            defer { _ = try? chmod(["-R", "-N"], root) }

            try setAccessList([entry], on: root)
            try assertPublished(.directory, at: location)

            // The next entry still decides.
            try setAccessList([entry, "group::everyone::deny,directory_inherit,only_inherit:read"], on: root)
            XCTAssertEqual(refusal(of: .directory, at: location), .writeNotPermitted, rule)
            XCTAssertNil(refusal(of: .regularFile, at: location), rule)

            // A delete grant to an unknown account does not let this user publish.
            try setAccessList(["group::everyone::deny:delete_child", entry], on: root)
            for kind in [WorkspaceFileSystemItemKind.regularFile, .directory] {
                XCTAssertEqual(refusal(of: kind, at: location), .writeNotPermitted, rule)
            }
        }
    }

    func testEntriesForTheOwnerApplyToTheUserWhoCreatesTheItem() throws {
        let location = try makeLocation()
        let root = location.rootURL
        defer { _ = try? chmod(["-R", "-N"], root) }

        try setAccessList([
            "group::everyone::deny:delete_child",
            "group::owner::allow,file_inherit,only_inherit:delete",
        ], on: root)
        try assertPublished(.regularFile, at: location)

        try setAccessList(["group::owner::deny,directory_inherit,only_inherit:read"], on: root)
        XCTAssertEqual(refusal(of: .directory, at: location), .writeNotPermitted)
    }

    func testInheritingAGroupListDenialUsesTheStagingRootsGroup() throws {
        let location = try makeLocation()
        let root = location.rootURL
        XCTAssertEqual(chown(root.path, uid_t.max, getegid()), 0)
        try setAccessList(["group::group::deny,directory_inherit,only_inherit:read"], on: root)
        defer { _ = try? chmod(["-R", "-N"], root) }

        XCTAssertEqual(refusal(of: .directory, at: location), .writeNotPermitted)
        try assertNotStaged(.directory, at: location, reason: .unreadable)
        try assertPublished(.regularFile, at: location)
    }

    func testAnInheritedGroupGrantCanPermitStagingRemoval() throws {
        let location = try makeLocation()
        let root = location.rootURL
        XCTAssertEqual(chown(root.path, uid_t.max, getegid()), 0)
        try setAccessList([
            "group::everyone::deny:delete_child",
            "group::group::allow,file_inherit,only_inherit:delete",
        ], on: root)
        defer { _ = try? chmod(["-R", "-N"], root) }

        XCTAssertNil(refusal(of: .regularFile, at: location))
        try assertPublished(.regularFile, at: location)
    }

    func testTheStagingGroupRuleDoesNotApplyToANonmember() throws {
        let location = try makeLocation(in: URL(fileURLWithPath: "/private/tmp", isDirectory: true))
        let root = location.rootURL
        try setAccessList(["group::group::deny,directory_inherit,only_inherit:read"], on: root)
        defer { _ = try? chmod(["-R", "-N"], root) }
        // Use the kernel as the control. Some runners belong to the group of /private/tmp.
        let control = root.appendingPathComponent("control")
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: false)
        try XCTSkipUnless(access(control.path, R_OK) == 0, "No nonmember staging root on this host")
        XCTAssertNil(refusal(of: .directory, at: location))
        try assertPublished(.directory, at: location)
    }

    func testCloneIgnoresRemovalAndInheritanceRulesOnTheDestinationOnly() throws {
        let location = try makeLocation()
        let parent = location.fileURL.deletingLastPathComponent()
        try setAccessList([
            "group::everyone::deny:delete_child",
            "group::everyone::deny,directory_inherit,only_inherit:read",
        ], on: parent)
        defer { _ = try? chmod(["-N"], parent) }

        try assertPublished(.directory, at: location)
    }

    func testPublicationPathCountsUTF8SeparatorsAndTheTerminatingNUL() throws {
        let location = try makeLocation()
        // FileManager cannot remove a tree whose absolute paths are this long.
        defer { _ = try? run("/bin/rm", ["-rf"], location.rootURL) }
        let parent = Array(repeating: String(repeating: "d", count: 200), count: 4).joined(separator: "/")
        try FileManager.default.createDirectory(
            at: location.rootURL.appendingPathComponent(parent, isDirectory: true),
            withIntermediateDirectories: true
        )
        for prefix in ["a", "文"] {
            let leaf = prefix + String(repeating: "n", count: 219 - prefix.utf8.count)
            let allowed = try location.rootAuthority.location(relativePath: "\(parent)/\(leaf)")
            let refused = try location.rootAuthority.location(relativePath: "\(parent)/\(leaf)x")
            XCTAssertEqual(allowed.relativePath.utf8.count, 1023)
            XCTAssertEqual(refused.relativePath.utf8.count, 1024)
            for kind in [WorkspaceFileSystemItemKind.regularFile, .directory] {
                XCTAssertNoThrow(try WorkspaceNoFollowItemInspector.requireParentAccepts(kind, at: allowed))
                XCTAssertThrowsError(try WorkspaceNoFollowItemInspector.requireParentAccepts(kind, at: refused)) {
                    XCTAssertEqual($0 as? WorkspaceFileOperationError, .pathTooLong)
                }
                try assertNotStaged(kind, at: refused, reason: .invalidName)
            }
            try assertPublished(prefix == "a" ? .regularFile : .directory, at: allowed)
        }
    }

    func testAnAccessListCanRefuseOnlyFilesOrOnlyFolders() throws {
        let location = try makeLocation()
        let folder = location.fileURL.deletingLastPathComponent()
        for refused in [WorkspaceFileSystemItemKind.directory, .regularFile] {
            let accepted: WorkspaceFileSystemItemKind = refused == .directory ? .regularFile : .directory
            let entry = "everyone deny " + (refused == .directory ? "add_subdirectory" : "add_file")
            try XCTSkipIf(chmod(["+a", entry], folder) != 0, "This volume does not support extended ACLs")
            defer { _ = try? chmod(["-N"], folder) }

            XCTAssertEqual(refusal(of: refused, at: location), .writeNotPermitted, entry)
            XCTAssertNil(refusal(of: accepted, at: location), entry)
        }
    }

    func testAReadOnlyFolderRefusesEveryItem() throws {
        let location = try makeLocation()
        let folder = location.fileURL.deletingLastPathComponent()
        XCTAssertNil(refusal(of: .regularFile, at: location))
        XCTAssertEqual(try chmod(["555"], folder), 0)
        defer { _ = try? chmod(["755"], folder) }

        XCTAssertEqual(refusal(of: .regularFile, at: location), .writeNotPermitted)
        XCTAssertEqual(refusal(of: .directory, at: location), .writeNotPermitted)
    }

    /// Publishing the staged item needs an exclusive rename, which exFAT and FAT32 do not advertise.
    func testAVolumeWithoutExclusiveRenameRefusesEveryItem() throws {
        let location = try makeLocation()
        for (isReadOnly, reason) in [
            (false, WorkspaceAnchoredFileSystemError.unsupportedVolume), (true, .readOnlyVolume),
        ] {
            let hooks = WorkspaceAnchoredFileSystem.Hooks(volumeWriteCapabilities: { _ in
                .init(isReadOnly: isReadOnly, exclusiveRename: false, swapRename: false)
            })
            XCTAssertEqual(refusal(of: .regularFile, at: location, hooks: hooks), reason)
            XCTAssertEqual(refusal(of: .directory, at: location, hooks: hooks), reason)
        }
    }

    private func refusal(
        of kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WorkspaceAnchoredFileSystemError? {
        do {
            try WorkspaceNoFollowItemInspector.requireParentAccepts(kind, at: location, hooks: hooks)
            return nil
        } catch {
            guard let refusal = error as? WorkspaceAnchoredFileSystemError else {
                XCTFail("Unexpected error: \(error)")
                return nil
            }
            return refusal
        }
    }

    private func create(
        _ kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemCreationOutcome {
        let operations = WorkspaceFileOperations()
        let parent = try WorkspaceNoFollowItemInspector.inspectParent(of: location)
        let components = location.relativePath.split(separator: "/")
        let directory = components.dropLast().joined(separator: "/")
        let name = try String(XCTUnwrap(components.last))
        if kind == .directory {
            return operations.createFolder(
                named: name, inDirectoryRelativePath: directory, rootAuthority: location.rootAuthority,
                expectingDirectory: parent
            )
        }
        return operations.createFile(
            named: name, inDirectoryRelativePath: directory, rootAuthority: location.rootAuthority,
            expectingDirectory: parent
        )
    }

    private func assertNotStaged(
        _ kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation,
        reason: WorkspaceItemMutationFailure
    ) throws {
        let before = try FileManager.default.contentsOfDirectory(atPath: location.rootURL.path).sorted()
        XCTAssertEqual(try create(kind, at: location), .notCreated(reason))
        XCTAssertThrowsError(try WorkspaceNoFollowItemInspector.inspect(at: location)) {
            XCTAssertEqual($0 as? WorkspaceAnchoredFileSystemError, .missing)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: location.rootURL.path).sorted(), before)
    }

    private func assertPublished(_ kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation) throws {
        try WorkspaceNoFollowItemInspector.requireParentAccepts(kind, at: location)
        let outcome = try create(kind, at: location)
        guard case let .createdAndDurable(created) = outcome else {
            return XCTFail("Expected durable publication, got \(outcome)")
        }
        XCTAssertEqual(created.location, location)
        XCTAssertEqual(created.expectation.kind, kind)
        XCTAssertEqual(try WorkspaceNoFollowItemInspector.inspectExact(at: location), created.expectation)
        let contents = try FileManager.default.contentsOfDirectory(atPath: location.rootURL.path)
        XCTAssertFalse(contents.contains { $0.hasPrefix(".plainsong-create-") })
    }

    /// Install entries in the specified order. Darwin's ACL text uses "read" for directory listing.
    private func setAccessList(_ entries: [String], on folder: URL) throws {
        let text = "!#acl 1\n" + entries.joined(separator: "\n") + "\n"
        let acl = try XCTUnwrap(acl_from_text(text))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        if acl_set_file(folder.path, ACL_TYPE_EXTENDED, acl) != 0 {
            let failure = errno
            try XCTSkipIf(failure == ENOTSUP || failure == EOPNOTSUPP, "No extended ACLs")
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }

    private func chmod(_ arguments: [String], _ folder: URL) throws -> Int32 {
        try run("/bin/chmod", arguments, folder)
    }

    private func run(_ tool: String, _ arguments: [String], _ folder: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments + [folder.path]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func makeLocation(
        in directory: URL = FileManager.default.temporaryDirectory
    ) throws -> WorkspaceFileSystemLocation {
        let root = directory
            .appendingPathComponent("WorkspaceItemCreationRefusalTests-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try WorkspaceFileSystemRootAuthority(rootURL: root).location(relativePath: "notes/new.md")
    }
}
