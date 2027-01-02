import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// Publication renames both the temporary file and the replaced one, and macOS refuses that when
/// an access list denies `delete`. The refused save used to leave its temporary file behind,
/// because that file carried the same entry and could not be removed either.
extension WorkspaceAnchoredFileSystemTests {
    func testSavingAFileThatDeniesDeleteIsRefusedWithoutATemporaryFile() throws {
        let fixture = try makeWriteFixture()
        defer { removeAccessListFixture(fixture) }
        try addAccessEntry("everyone deny delete", to: fixture.destination)

        // Each attempt left another file, so save twice.
        try assertSaveIsRefusedCleanly(fixture, identity: XCTUnwrap(fixture.originalIdentity))
        try assertSaveIsRefusedCleanly(fixture, identity: XCTUnwrap(fixture.originalIdentity))
    }

    func testSavingAFileThatInheritedDenyDeleteIsRefusedWithoutATemporaryFile() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { removeAccessListFixture(fixture) }
        try addAccessEntry("everyone deny delete,file_inherit", to: fixture.root)
        // Not atomic: the inherited entry would refuse Foundation's rename too.
        try Data("original".utf8).write(to: fixture.destination)
        XCTAssertEqual(try accessList(at: fixture.destination)?.contains("deny,inherited:delete"), true)

        try assertSaveIsRefusedCleanly(fixture, identity: writeFileIdentity(at: fixture.destination))
    }

    func testSavingInAFolderThatDeniesDeletingItemsIsRefusedWithoutATemporaryFile() throws {
        let fixture = try makeWriteFixture()
        defer { removeAccessListFixture(fixture) }
        try addAccessEntry("everyone deny delete_child", to: fixture.root)

        try assertSaveIsRefusedCleanly(fixture, identity: XCTUnwrap(fixture.originalIdentity))
    }

    func testRefusedSaveThroughSeparateStagingLeavesNoTemporaryFile() throws {
        let fixture = try makeWriteFixture()
        defer { removeAccessListFixture(fixture) }
        try addAccessEntry("everyone deny delete", to: fixture.destination)
        let staging = fixture.parent.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let recorder = WorkspaceInjectedCallRecorder(failures: [.createSiblingTemporary: .unreadable])

        try assertSaveIsRefusedCleanly(
            fixture,
            identity: XCTUnwrap(fixture.originalIdentity),
            hooks: recorder.hooks(itemReplacementDirectory: { _ in staging })
        )

        // The writer removes the staging folder only when nothing is left in it.
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testNewFileThatWouldInheritDenyDeleteIsRefusedWithoutATemporaryFile() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { removeAccessListFixture(fixture) }
        try addAccessEntry("everyone deny delete,file_inherit", to: fixture.root)

        let outcome = write(to: fixture, expecting: .missing)

        let result = try XCTUnwrap(requireNotCommitted(outcome, reason: .writeNotPermitted))
        XCTAssertEqual(result.artifactState, .none)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
    }

    /// The folder's entry was added after the file, so the file itself may be replaced. Only the
    /// temporary file inherits the entry, and it must not decide the save or stay on the result.
    func testSaveDoesNotTakeAnEntryThatOnlyTheTemporaryFileInherits() throws {
        let fixture = try makeWriteFixture()
        defer { removeAccessListFixture(fixture) }
        try addAccessEntry("everyone deny delete,file_inherit", to: fixture.root)
        XCTAssertNil(try accessList(at: fixture.destination))

        let outcome = try write(to: fixture, expecting: .existing(XCTUnwrap(fixture.originalIdentity)))

        XCTAssertEqual(requireDurable(outcome)?.cleanupState, WorkspaceFileWriteArtifactState.none)
        XCTAssertEqual(try writeText(at: fixture.destination), "replacement bytes")
        XCTAssertNil(try accessList(at: fixture.destination))
        try assertNoWriteArtifacts(for: fixture)
    }

    private func assertSaveIsRefusedCleanly(
        _ fixture: WorkspaceWriteFixture,
        identity: WorkspaceFileSystemIdentity,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let originalAccessList = try accessList(at: fixture.destination)

        let outcome = write(to: fixture, expecting: .existing(identity), hooks: hooks)

        let result = try XCTUnwrap(
            requireNotCommitted(outcome, reason: .writeNotPermitted, file: file, line: line)
        )
        XCTAssertEqual(
            MarkdownFileStoreError.notCommitted(result, destinationURL: fixture.destination),
            .writeNotPermitted(fixture.destination),
            file: file,
            line: line
        )
        XCTAssertEqual(try writeText(at: fixture.destination), "original", file: file, line: line)
        XCTAssertEqual(try writeFileIdentity(at: fixture.destination), identity, file: file, line: line)
        XCTAssertEqual(try accessList(at: fixture.destination), originalAccessList, file: file, line: line)
        try assertNoWriteArtifacts(for: fixture, file: file, line: line)
    }

    private func addAccessEntry(_ entry: String, to url: URL) throws {
        try XCTSkipIf(runChmod(["+a", entry, url.path]) != 0, "This volume does not support extended ACLs")
    }

    /// Entries that deny `delete` would also keep the fixture from being removed.
    private func removeAccessListFixture(_ fixture: WorkspaceWriteFixture) {
        _ = try? runChmod(["-RN", fixture.parent.path])
        try? FileManager.default.removeItem(at: fixture.parent)
    }

    private func runChmod(_ arguments: [String]) throws -> Int32 {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = arguments
        try chmod.run()
        chmod.waitUntilExit()
        return chmod.terminationStatus
    }

    private func accessList(at url: URL) throws -> String? {
        guard let acl = url.path.withCString({ acl_get_file($0, ACL_TYPE_EXTENDED) }) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let text = try XCTUnwrap(acl_to_text(acl, nil))
        defer { acl_free(UnsafeMutableRawPointer(text)) }
        return String(cString: text)
    }
}
