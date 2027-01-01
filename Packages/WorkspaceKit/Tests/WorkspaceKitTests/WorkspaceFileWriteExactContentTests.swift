import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

extension WorkspaceAnchoredFileSystemTests {
    func testPreparedSavePreservesAnExternalRewriteWithEquivalentUnicode() throws {
        let original = "café"
        let fixture = try makeWriteFixture(originalText: original)
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let store = MarkdownFileStore()
        let read = try store.loadResult(at: fixture.location)
        let expectation = WorkspaceNoFollowFileWriteExpectation.existingContent(
            read.metadata.identity, sha256Digest: read.sha256Digest
        )
        let external = Data("cafe\u{301}".utf8)
        try overwriteInPlace(external, at: fixture.destination)
        for previous in [original, "cafe\u{301}"] {
            let prepared = WorkspacePreparedMarkdownSave(text: "replacement", previousText: previous)
            let outcome = try store.save(prepared, at: fixture.location, expecting: expectation)
            _ = try XCTUnwrap(requireNotCommitted(outcome, reason: .changedContent))
            XCTAssertEqual(try Data(contentsOf: fixture.destination), external)
        }
    }

    func testNoCopyInputKeepsStagedBytesAndDigestWhenBackingChanges() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let expected = Data(repeating: 0x61, count: 65537)
        let backing = UnsafeMutableRawPointer.allocate(byteCount: expected.count, alignment: 1)
        defer { backing.deallocate() }
        _ = expected.copyBytes(to: UnsafeMutableRawBufferPointer(start: backing, count: expected.count))
        let input = Data(bytesNoCopy: backing, count: expected.count, deallocator: .none)
        let mutation = SynchronousMutation { backing.storeBytes(of: UInt8(0x62), as: UInt8.self) }
        let hooks = WorkspaceAnchoredFileSystem.Hooks(eventHandler: { event in
            if event == .temporaryFilePrepared { mutation.run() }
        })

        let outcome = WorkspaceNoFollowFileWriter.write(input, to: fixture.location, expecting: .missing, hooks: hooks)

        XCTAssertEqual(input.first, 0x62)
        let durable = try XCTUnwrap(requireDurable(outcome))
        XCTAssertEqual(try Data(contentsOf: fixture.destination), expected)
        XCTAssertEqual(durable.sha256Digest, WorkspaceAnchoredFileSystem.sha256Digest(expected))
    }

    func testTemporaryCreationRaceIsTruncatedAndDurableBytesStayExact() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let originalIdentity = try XCTUnwrap(fixture.originalIdentity)
        let expected = Data("replacement bytes".utf8)
        let mutation = SynchronousMutation {
            let temporary = try self.onlyWriteTemporaryURL(for: fixture)
            let status = try self.noFollowStatus(at: temporary)
            guard status.st_mode & mode_t(0o777) == mode_t(0o600) else {
                throw WorkspaceWriteTestError.unexpectedPermissions
            }
            try self.overwriteInPlace(
                Data("racing payload with a tail that must disappear".utf8),
                at: temporary
            )
        }
        let hooks = WorkspaceAnchoredFileSystem.Hooks(eventHandler: { event in
            if event == .temporaryFileCreated { mutation.run() }
        })

        let outcome = WorkspaceNoFollowFileWriter.write(
            expected,
            to: fixture.location,
            expecting: .existing(originalIdentity),
            hooks: hooks
        )

        try mutation.rethrowIfFailed()
        let durable = try XCTUnwrap(requireDurable(outcome))
        XCTAssertEqual(try Data(contentsOf: fixture.destination), expected)
        XCTAssertEqual(durable.metadata.byteCount, Int64(expected.count))
    }

    func testSameSizeMutationAfterTemporaryPreparationCannotCommit() throws {
        try assertPreparedMutationCannotCommit(
            Data("XXXXXXXXXXXXXXXXX".utf8),
            at: .temporaryFilePrepared
        )
    }

    func testLongerMutationAfterTemporaryPreparationCannotCommit() throws {
        try assertPreparedMutationCannotCommit(
            Data("replacement bytes plus a racing tail".utf8),
            at: .temporaryFilePrepared
        )
    }

    func testMutationImmediatelyBeforeRenameCannotCommit() throws {
        try assertPreparedMutationCannotCommit(
            Data("replacement bytes plus precommit corruption".utf8),
            at: .willCommit(.swap)
        )
    }

    func testMutationAfterRenameRollsBackInsteadOfReportingDurable() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let originalIdentity = try XCTUnwrap(fixture.originalIdentity)
        let mutation = SynchronousMutation {
            try self.overwriteInPlace(
                Data("corrupted committed bytes".utf8),
                at: fixture.destination
            )
        }
        let hooks = WorkspaceAnchoredFileSystem.Hooks(eventHandler: { event in
            if event == .didCommit(.swap) { mutation.run() }
        })

        let outcome = write(
            to: fixture,
            expecting: .existing(originalIdentity),
            hooks: hooks
        )

        try mutation.rethrowIfFailed()
        let result = try XCTUnwrap(requireNotCommitted(outcome, reason: .changedContent))
        XCTAssertEqual(result.artifactState, .none)
        XCTAssertEqual(try writeText(at: fixture.destination), "original")
        XCTAssertEqual(try writeFileIdentity(at: fixture.destination), originalIdentity)
        try assertNoWriteArtifacts(for: fixture)
    }

    func testEmptyExistingWriteIsExactAndDurable() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let originalIdentity = try XCTUnwrap(fixture.originalIdentity)

        let outcome = WorkspaceNoFollowFileWriter.write(
            Data(),
            to: fixture.location,
            expecting: .existing(originalIdentity),
            hooks: .production
        )

        let durable = try XCTUnwrap(requireDurable(outcome))
        XCTAssertEqual(try Data(contentsOf: fixture.destination), Data())
        XCTAssertEqual(durable.metadata.byteCount, 0)
        XCTAssertEqual(durable.metadata, try WorkspaceAnchoredFileSystem.validate(fixture.location))
    }

    func testEmptyMissingWriteIsExactAndDurable() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { try? FileManager.default.removeItem(at: fixture.parent) }

        let outcome = WorkspaceNoFollowFileWriter.write(
            Data(),
            to: fixture.location,
            expecting: .missing,
            hooks: .production
        )

        let durable = try XCTUnwrap(requireDurable(outcome))
        XCTAssertEqual(try Data(contentsOf: fixture.destination), Data())
        XCTAssertEqual(durable.metadata.byteCount, 0)
        XCTAssertEqual(durable.metadata, try WorkspaceAnchoredFileSystem.validate(fixture.location))
    }

    private func assertPreparedMutationCannotCommit(
        _ mutationData: Data,
        at event: WorkspaceAnchoredFileSystem.Event
    ) throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let originalIdentity = try XCTUnwrap(fixture.originalIdentity)
        let mutation = SynchronousMutation {
            try self.overwriteInPlace(
                mutationData,
                at: self.onlyWriteTemporaryURL(for: fixture)
            )
        }
        let hooks = WorkspaceAnchoredFileSystem.Hooks(eventHandler: { observedEvent in
            if observedEvent == event { mutation.run() }
        })

        let outcome = write(
            to: fixture,
            expecting: .existing(originalIdentity),
            hooks: hooks
        )

        try mutation.rethrowIfFailed()
        let result = try XCTUnwrap(requireNotCommitted(outcome, reason: .changedContent))
        XCTAssertEqual(result.artifactState, .none)
        XCTAssertEqual(try writeText(at: fixture.destination), "original")
        XCTAssertEqual(try writeFileIdentity(at: fixture.destination), originalIdentity)
        try assertNoWriteArtifacts(for: fixture)
    }

    private func onlyWriteTemporaryURL(for fixture: WorkspaceWriteFixture) throws -> URL {
        let temporaryURLs = try writeTemporaryURLs(
            in: fixture.destination.deletingLastPathComponent()
        )
        guard temporaryURLs.count == 1, let temporaryURL = temporaryURLs.first else {
            throw WorkspaceWriteTestError.missingTemporary
        }
        return temporaryURL
    }

    private func overwriteInPlace(_ data: Data, at url: URL) throws {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw WorkspaceWriteTestError.openFailed }
        defer { Darwin.close(descriptor) }
        guard Darwin.ftruncate(descriptor, 0) == 0 else {
            throw WorkspaceWriteTestError.truncateFailed
        }
        try WorkspaceAnchoredFileSystem.writeAllBytes(data, descriptor: descriptor)
        guard Darwin.fsync(descriptor) == 0 else {
            throw WorkspaceWriteTestError.syncFailed
        }
    }

    /// Permissions or a Finder tag set while a save is being prepared belong to a file the save has not seen.
    func testAPermissionChangeWhileASaveIsPreparedStopsTheSwap() throws {
        let fixture = try makeWriteFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let read = try MarkdownFileStore().loadResult(at: fixture.location)
        let path = fixture.destination.path(percentEncoded: false)
        let mutation = SynchronousMutation { XCTAssertEqual(Darwin.chmod(path, 0o600), 0) }
        let hooks = WorkspaceAnchoredFileSystem.Hooks(eventHandler: { event in
            if event == .temporaryFilePrepared { mutation.run() }
        })

        let outcome = write(to: fixture, expecting: .existingContent(
            read.metadata.identity, sha256Digest: read.sha256Digest
        ), hooks: hooks)

        _ = try XCTUnwrap(requireNotCommitted(outcome, reason: .unstable))
        XCTAssertEqual(try String(contentsOf: fixture.destination, encoding: .utf8), "original")
    }
}

private enum WorkspaceWriteTestError: Error {
    case missingTemporary
    case unexpectedPermissions
    case openFailed
    case truncateFailed
    case syncFailed
}
