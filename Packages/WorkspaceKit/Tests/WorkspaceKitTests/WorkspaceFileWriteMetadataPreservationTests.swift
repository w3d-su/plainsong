import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// A save publishes a new inode, so everything the replaced file carried besides its bytes
/// and rwx bits used to vanish at the first autosave. Extended attributes (Finder tags
/// included), the extended ACL, the hidden flag and the creation date now follow the content.
extension WorkspaceAnchoredFileSystemTests {
    private static let finderTags = "com.apple.metadata:_kMDItemUserTags"

    func testSavePreservesExtendedAttributesIncludingFinderTags() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let tags = try setFinderTags(at: fixture.destination)
        try setExtendedAttribute("org.plainsong.test", Data("kept".utf8), at: fixture.destination)
        try setExtendedAttribute("org.plainsong.empty", Data(), at: fixture.destination)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertNotNil(requireDurable(outcome))
        XCTAssertNotEqual(try writeFileIdentity(at: fixture.destination), fixture.originalIdentity)
        XCTAssertEqual(try extendedAttribute(Self.finderTags, at: fixture.destination), tags)
        XCTAssertEqual(try extendedAttribute("org.plainsong.test", at: fixture.destination), Data("kept".utf8))
        XCTAssertEqual(try extendedAttribute("org.plainsong.empty", at: fixture.destination), Data())
        let tagNames = try URL(fileURLWithPath: fixture.destination.path)
            .resourceValues(forKeys: [.tagNamesKey]).tagNames
        XCTAssertEqual(tagNames, ["Blue", "Draft"])
        try assertNoWriteArtifacts(for: fixture)
    }

    func testSavePreservesTheCreationDate() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: fixture.destination.path)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertNotNil(requireDurable(outcome))
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.destination.path)
        let restored = try XCTUnwrap(attributes[.creationDate] as? Date)
        XCTAssertEqual(restored.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 1)
    }

    func testSavePreservesTheExtendedACL() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        try addAccessRule("everyone allow readattr,readextattr", at: fixture.destination)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertNotNil(requireDurable(outcome))
        let description = try XCTUnwrap(accessList(at: fixture.destination))
        XCTAssertTrue(description.contains("allow") && description.contains("readextattr"), description)
    }

    func testSavingAReadOnlyFileKeepsItsAttributesAndMode() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        try setExtendedAttribute("org.plainsong.test", Data("kept".utf8), at: fixture.destination)
        XCTAssertEqual(chmod(fixture.destination.path, 0o444), 0)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertNotNil(requireDurable(outcome))
        XCTAssertEqual(try extendedAttribute("org.plainsong.test", at: fixture.destination), Data("kept".utf8))
        XCTAssertEqual(try noFollowStatus(at: fixture.destination).st_mode & mode_t(0o777), 0o444)
    }

    /// The replacement inherits the folder's access list; the replaced file, older than the
    /// list, never had it.
    func testSaveDoesNotAddAnAccessListInheritedFromTheFolder() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        try addAccessRule("everyone allow read,write,file_inherit", at: fixture.root)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertNotNil(requireDurable(outcome))
        XCTAssertNil(try accessList(at: fixture.destination))
    }

    func testReadOnlySaveKeepsFinderTagsWhenInheritedACLDeniesWritingAttributes() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let tags = try setFinderTags(at: fixture.destination)
        XCTAssertEqual(chmod(fixture.destination.path, 0o444), 0)
        try addAccessRule("everyone deny writeextattr,file_inherit,only_inherit", at: fixture.root)
        XCTAssertNil(try accessList(at: fixture.destination))
        let sibling = fixture.root.appendingPathComponent("control.md")
        try Data().write(to: sibling)
        let inherited = try XCTUnwrap(accessList(at: sibling))
        XCTAssertTrue(inherited.contains("deny") && inherited.contains("writeextattr"), inherited)

        try assertTaggedReplacement(fixture, tags: tags, expectedMode: 0o444)
    }

    func testSaveKeepsFinderTagsWhenUmaskRemovesOwnerWrite() throws {
        try runInIsolatedProcess {
            let fixture = try makeWriteFixture()
            defer { try? FileManager.default.removeItem(at: fixture.parent) }
            let tags = try setFinderTags(at: fixture.destination)
            XCTAssertEqual(chmod(fixture.destination.path, 0o644), 0)

            let previous = umask(0o222)
            defer { umask(previous) }
            try assertTaggedReplacement(fixture, tags: tags, expectedMode: 0o644)
        }
    }

    func testSaveKeepsZeroModeHiddenFlagAndRestrictiveACL() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        XCTAssertEqual(chflags(fixture.destination.path, UInt32(UF_HIDDEN)), 0)
        // No POSIX read bits. The ACL must still allow the original to be opened.
        try addAccessRule("user:\(NSUserName()) allow read", at: fixture.destination)
        try addAccessRule("everyone deny writeattr,writeextattr", at: fixture.destination)
        XCTAssertEqual(chmod(fixture.destination.path, 0), 0)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertEqual(try XCTUnwrap(requireDurable(outcome)).cleanupState, .none)
        let status = try noFollowStatus(at: fixture.destination)
        XCTAssertEqual(status.st_mode & 0o7777, 0)
        XCTAssertNotEqual(status.st_flags & UInt32(UF_HIDDEN), 0)
        let description = try XCTUnwrap(accessList(at: fixture.destination))
        XCTAssertTrue(description.contains("deny") && description.contains("writeattr"), description)
        XCTAssertTrue(description.contains("writeextattr") && description.contains("allow"), description)
        XCTAssertEqual(chmod(fixture.destination.path, 0o600), 0)
        XCTAssertEqual(try writeText(at: fixture.destination), "replacement bytes")
        try assertNoWriteArtifacts(for: fixture)
    }

    func testSaveKeepsAHiddenFileHidden() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        XCTAssertEqual(chflags(fixture.destination.path, UInt32(UF_HIDDEN)), 0)

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertNotNil(requireDurable(outcome))
        XCTAssertNotEqual(try noFollowStatus(at: fixture.destination).st_flags & UInt32(UF_HIDDEN), 0)
    }

    func testSaveToAMissingDestinationAppliesTheUmask() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { try? FileManager.default.removeItem(at: fixture.parent) }

        let outcome = write(to: fixture, expecting: .missing)

        XCTAssertNotNil(requireDurable(outcome))
        let mode = try noFollowStatus(at: fixture.destination).st_mode & mode_t(0o777)
        XCTAssertEqual(mode, mode_t(0o666) & ~Self.currentUmask)
    }

    func testOnlySystemOwnedAttributesAreLeftBehind() {
        for name in ["com.apple.macl", "com.apple.provenance", "com.apple.decmpfs", "com.apple.system.Security"] {
            XCTAssertFalse(WorkspaceAnchoredFileSystem.isPreservedExtendedAttribute(name), name)
        }
        for name in [
            "com.apple.metadata:_kMDItemUserTags",
            "com.apple.FinderInfo",
            "com.apple.quarantine",
            "com.apple.metadata:kMDItemWhereFroms",
            "org.example.custom",
        ] {
            XCTAssertTrue(WorkspaceAnchoredFileSystem.isPreservedExtendedAttribute(name), name)
        }
    }

    /// Reads the process umask without leaving it changed.
    static var currentUmask: mode_t {
        let mask = umask(0o022)
        umask(mask)
        return mask
    }

    private func assertTaggedReplacement(_ fixture: WorkspaceWriteFixture, tags: Data, expectedMode: mode_t) throws {
        var inspectedTemporary = false
        let inspection = SynchronousMutation {
            let temporary = try XCTUnwrap(self.writeTemporaryURLs(in: fixture.root).first)
            XCTAssertEqual(try self.noFollowStatus(at: temporary).st_mode & 0o7777, 0o600)
            XCTAssertNil(try self.accessList(at: temporary))
            inspectedTemporary = true
        }
        let hooks = WorkspaceAnchoredFileSystem.Hooks(eventHandler: { event in
            if event == .temporaryFileCreated { inspection.run() }
        })
        let identity = try XCTUnwrap(fixture.originalIdentity)

        let outcome = write(to: fixture, expecting: .existing(identity), hooks: hooks)

        try inspection.rethrowIfFailed()
        XCTAssertTrue(inspectedTemporary)
        let durable = try XCTUnwrap(requireDurable(outcome))
        XCTAssertEqual(durable.cleanupState, .none)
        XCTAssertNotEqual(durable.metadata.identity, identity)
        XCTAssertEqual(try writeText(at: fixture.destination), "replacement bytes")
        XCTAssertEqual(try extendedAttribute(Self.finderTags, at: fixture.destination), tags)
        XCTAssertEqual(try noFollowStatus(at: fixture.destination).st_mode & 0o7777, expectedMode)
        XCTAssertNil(try accessList(at: fixture.destination))
        try assertNoWriteArtifacts(for: fixture)
    }

    /// The mask is process-wide. Run just this method in a fresh XCTest runner, even under
    /// Xcode, and require a receipt so a filter selecting zero tests cannot pass.
    private func runInIsolatedProcess(test: String = #function, _ body: () throws -> Void) throws {
        let key = "PLAINSONG_UMASK_TEST_RECEIPT"
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") }
        if let receipt = environment[key] {
            try body()
            print(receipt)
            return
        }
        let receipt = UUID().uuidString
        environment[key] = receipt
        let method = test.prefix { $0 != "(" }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = [
            "xctest", "-XCTest", "\(String(reflecting: Self.self))/\(method)", Bundle(for: Self.self).bundlePath,
        ]
        child.environment = environment
        let output = Pipe()
        child.standardOutput = output
        child.standardError = output
        try child.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        let log = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(child.terminationStatus, 0, log)
        XCTAssertTrue(log.contains(receipt), log)
    }

    private func addAccessRule(_ rule: String, at url: URL) throws {
        let volume = try url.resourceValues(forKeys: [.volumeSupportsExtendedSecurityKey])
        try XCTSkipIf(volume.volumeSupportsExtendedSecurity == false, "This volume does not support extended ACLs")
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", rule, url.path]
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0, rule)
    }

    private func accessList(at url: URL) throws -> String? {
        guard let acl = url.path.withCStringPreservingErrno({ acl_get_file($0, ACL_TYPE_EXTENDED) }) else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let text = try XCTUnwrap(acl_to_text(acl, nil))
        defer { acl_free(UnsafeMutableRawPointer(text)) }
        return String(cString: text)
    }

    private func setFinderTags(at url: URL) throws -> Data {
        let tags = try PropertyListSerialization.data(
            fromPropertyList: ["Blue\n4", "Draft"],
            format: .binary,
            options: 0
        )
        try setExtendedAttribute(Self.finderTags, tags, at: url)
        return tags
    }

    private func setExtendedAttribute(_ name: String, _ value: Data, at url: URL) throws {
        let result = value.withUnsafeBytes { bytes in
            url.path.withCString { setxattr($0, name, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func extendedAttribute(_ name: String, at url: URL) throws -> Data? {
        let size = url.path.withCString { getxattr($0, name, nil, 0, 0, XATTR_NOFOLLOW) }
        guard size >= 0 else { return nil }
        var value = [UInt8](repeating: 0, count: max(size, 1))
        let read = url.path.withCString { getxattr($0, name, &value, size, 0, XATTR_NOFOLLOW) }
        guard read == size else { throw POSIXError(.EIO) }
        return Data(value.prefix(size))
    }
}
