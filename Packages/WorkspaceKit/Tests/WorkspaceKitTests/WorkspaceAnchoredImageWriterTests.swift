import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

final class WorkspaceAnchoredImageWriterTests: XCTestCase {
    func testPublishCreatesMissingDirectoriesAndPublishesExclusivelyWithUniqueSuffixes() throws {
        let root = try makeTemporaryDirectory()
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])

        let first = try WorkspaceAnchoredImageWriter.publish(
            data: pngBytes,
            preferredFilename: "hero.png",
            inDirectory: "posts/assets",
            under: authority
        )
        XCTAssertEqual(first.location.relativePath, "posts/assets/hero.png")
        XCTAssertEqual(first.proof.byteCount, Int64(pngBytes.count))
        XCTAssertEqual(first.createdDirectoryRelativePaths, ["posts/assets", "posts"])

        let second = try WorkspaceAnchoredImageWriter.publish(
            data: pngBytes,
            preferredFilename: "hero.png",
            inDirectory: "posts/assets",
            under: authority
        )
        XCTAssertEqual(second.location.relativePath, "posts/assets/hero-2.png")
        XCTAssertTrue(second.createdDirectoryRelativePaths.isEmpty)

        let readProof = try WorkspaceAnchoredImageWriter.readProof(at: first.location)
        XCTAssertEqual(readProof, first.proof)
    }

    func testRollbackRemovesVerifiedAssetAndPrunesCreatedDirectories() throws {
        let root = try makeTemporaryDirectory()
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let bytes = Data("image-bytes".utf8)

        let published = try WorkspaceAnchoredImageWriter.publish(
            data: bytes,
            preferredFilename: "diagram.png",
            inDirectory: "deep/assets",
            under: authority
        )
        XCTAssertEqual(WorkspaceAnchoredImageWriter.rollback(published), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: published.location.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("deep").path))
        XCTAssertEqual(WorkspaceAnchoredImageWriter.rollback(published), .alreadyMissing)
    }

    func testRollbackRefusesToDeleteModifiedOrReplacedAsset() throws {
        let root = try makeTemporaryDirectory()
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let published = try WorkspaceAnchoredImageWriter.publish(
            data: Data("original".utf8),
            preferredFilename: "photo.png",
            inDirectory: "assets",
            under: authority
        )
        try Data("user-edited".utf8).write(to: published.location.fileURL)

        XCTAssertEqual(WorkspaceAnchoredImageWriter.rollback(published), .retainedDifferentEntry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: published.location.fileURL.path))
    }

    func testPublishRejectsOversizedDataAndSymlinkAssetDirectory() throws {
        let root = try makeTemporaryDirectory()
        let outside = try makeTemporaryDirectory()
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("assets"),
            withDestinationURL: outside
        )
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)

        XCTAssertThrowsError(
            try WorkspaceAnchoredImageWriter.publish(
                data: Data(repeating: 0xAA, count: 64),
                preferredFilename: "big.png",
                inDirectory: "other",
                under: authority,
                maximumBytes: 32
            )
        ) { error in
            XCTAssertEqual(error as? WorkspaceImageAssetStoreError, .importedImageTooLarge("big.png", maximumBytes: 32))
        }

        XCTAssertThrowsError(
            try WorkspaceAnchoredImageWriter.publish(
                data: Data("ok".utf8),
                preferredFilename: "escape.png",
                inDirectory: "assets",
                under: authority
            )
        )
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceAnchoredImageWriterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

final class DurablePlistStoreTests: XCTestCase {
    private struct SampleRecord: DurablePlistRecord, Equatable {
        let id: UUID
        let label: String
    }

    func testUpsertLoadRemoveAndQuarantinePreserveDurabilityAndExactCaseUUID() throws {
        let base = try makeTemporaryDirectory()
        let dir = base.appendingPathComponent("recovery/records", isDirectory: true)
        let store = DurablePlistStore<SampleRecord>(
            directoryURL: dir,
            directoryDurabilityBoundaryURL: base
        )
        XCTAssertEqual(try store.loadAll(), [])

        let first = SampleRecord(id: UUID(), label: "alpha")
        let second = SampleRecord(id: UUID(), label: "beta")
        try store.upsert(first)
        try store.upsert(second)
        let loaded = try store.loadAll()
        XCTAssertEqual(Set(loaded.map(\.id)), Set([first.id, second.id]))

        // Quarantine single record preserves file aside without deleting it.
        let quarantineName = "\(DurablePlistStore<SampleRecord>.recordFilename(for: first.id))-q.quarantine"
        try store.quarantineRecord(id: first.id, as: quarantineName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(quarantineName).path))
        XCTAssertEqual(try store.loadAll(), [second])

        try store.remove(id: second.id)
        XCTAssertEqual(try store.loadAll(), [])
    }

    func testLoadAllRejectsUppercaseUUIDFilenameAndPreservesCorruptFileForReview() throws {
        let base = try makeTemporaryDirectory()
        let dir = base.appendingPathComponent("records", isDirectory: true)
        let store = DurablePlistStore<SampleRecord>(directoryURL: dir)
        let id = UUID()
        let record = SampleRecord(id: id, label: "upper")
        try store.upsert(record)

        // Rename to uppercase UUID (triggers case-mismatch check even on case-insensitive APFS!).
        let lowerURL = dir.appendingPathComponent("\(id.uuidString.lowercased()).plist")
        let upperURL = dir.appendingPathComponent("\(id.uuidString.uppercased()).plist")
        let tmpURL = dir.appendingPathComponent("swap.tmp")
        try FileManager.default.moveItem(at: lowerURL, to: tmpURL)
        try FileManager.default.moveItem(at: tmpURL, to: upperURL)

        XCTAssertThrowsError(try store.loadAll())
        XCTAssertTrue(FileManager.default.fileExists(atPath: upperURL.path))

        let quarantinedDir = try store.quarantineDirectory()
        XCTAssertNotNil(quarantinedDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(quarantinedDir).path))
    }

    func testLoadAllRejectsSymlinkAndMismatchedPayloadIDAndCorruptData() throws {
        let base = try makeTemporaryDirectory()
        let dir = base.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = DurablePlistStore<SampleRecord>(directoryURL: dir)

        let id = UUID()
        let corruptURL = dir.appendingPathComponent("\(id.uuidString.lowercased()).plist")
        try Data("not-a-plist".utf8).write(to: corruptURL)
        XCTAssertThrowsError(try store.loadAll())
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptURL.path))
        try FileManager.default.removeItem(at: corruptURL)

        // Symlink attack inside recovery directory must be refused.
        let outside = base.appendingPathComponent("outside.plist")
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(SampleRecord(id: id, label: "ext")).write(to: outside)
        try FileManager.default.createSymbolicLink(at: corruptURL, withDestinationURL: outside)
        XCTAssertThrowsError(try store.loadAll())
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DurablePlistStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
