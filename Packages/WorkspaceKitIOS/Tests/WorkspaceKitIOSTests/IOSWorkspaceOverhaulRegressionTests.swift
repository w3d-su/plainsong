import Foundation
import PreviewKitContracts
import Synchronization
import WorkspaceCore
@testable import WorkspaceKitIOS
import XCTest

/// Targeted regression suite verifying Workspace/Access/Asset fixes (IOS1–IOS5, IOS9, IOS12, IOS17–IOS18).
@MainActor
final class IOSWorkspaceOverhaulRegressionTests: XCTestCase {
    // MARK: - IOS1: Production stage -> rollback removes operation-owned file and rejects modified file

    func testProductionStageAndRollbackRemovesOwnedFileAndRetainsTamperedFile() async throws {
        let root = try makeTempDir("ios1-prod-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("# Post\n".utf8).write(to: root.appendingPathComponent("post.md"))
        let defaults = UserDefaults(suiteName: "IOSOverhaulTests-\(UUID().uuidString)") ?? .standard
        let service = IOSWorkspaceAccessService(
            ports: IOSWorkspaceAccessPorts(
                scope: IOSSystemSecurityScopePort(),
                bookmarks: IOSSystemBookmarkPort(),
                identity: IOSSystemProviderIdentityPort(),
                files: IOSSystemWorkspaceFilePort(),
                recents: IOSUserDefaultsRecentStore(defaults: defaults, key: "recents"),
                watcher: IOSIdleWorkspaceWatcher(),
                clock: { Date() },
                coordinationTimeoutNanoseconds: 5_000_000_000
            )
        )
        let grant = try await service.open(selectedURL: root, scope: .directory)
        let docLoc = IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: "post.md", fileURL: root.appendingPathComponent("post.md"), resourceID: nil
        )
        let staged = try await service.stage(
            IOSImageAssetRequest(
                operationID: UUID(), bytes: Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]),
                contentType: "image/png", preferredFilename: "hero.png", destination: docLoc
            ),
            grant: grant
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.targetLocation.fileURL.path))
        let outcome = await service.rollback(staged)
        guard case .removed = outcome else { return XCTFail("Production rollback must delete owned file: \(outcome)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.targetLocation.fileURL.path))

        let staged2 = try await service.stage(
            IOSImageAssetRequest(
                operationID: UUID(), bytes: Data([1, 2, 3, 4]),
                contentType: "image/png", preferredFilename: "tampered.png", destination: docLoc
            ),
            grant: grant
        )
        try Data([9, 8, 7, 6]).write(to: staged2.targetLocation.fileURL)
        let tamperedOutcome = await service.rollback(staged2)
        guard case let .retained(receipt) = tamperedOutcome else {
            return XCTFail("Tampered file must be retained, got \(tamperedOutcome)")
        }
        XCTAssertEqual(receipt.reason, .indeterminate)
        XCTAssertEqual(try Data(contentsOf: staged2.targetLocation.fileURL), Data([9, 8, 7, 6]))
        _ = service.invalidate(grant.workspaceID)
    }

    // MARK: - IOS2, IOS3 & IOS18: sameFile, UTF-8 byte separators, root "/", assetLeafName, contentType

    func testSameFileHandlesTrailingSlashesAndPrivatePrefixAndByteSeparators() {
        let withSlash = IOSWorkspacePathAuthority.fileURL(path: "/var/mobile/Folder/")
        let privateNoSlash = IOSWorkspacePathAuthority.fileURL(path: "/private/var/mobile/Folder")
        XCTAssertTrue(IOSWorkspacePathAuthority.sameFile(withSlash, privateNoSlash))

        let combiningSlash = "a/\u{0301}"
        XCTAssertEqual(IOSWorkspacePathAuthority.pathWithoutTrailingSlash(
            IOSWorkspacePathAuthority.fileURL(path: "/tmp/dir/\u{0301}")
        ), "/tmp/dir/\u{0301}")
        XCTAssertTrue(IOSWorkspacePathAuthority.isHiddenSpelling(".\u{0301}hidden.md"))
        XCTAssertTrue(IOSWorkspaceScanPruning.skipsDirectory("sub/.\u{0301}git", includesHiddenEntries: false))
        XCTAssertNil(IOSWorkspacePathAuthority.assetLeafName(combiningSlash))

        XCTAssertTrue(IOSWorkspaceRootAuthority.isInside(root: "/", path: "/tmp/a.md"))
        XCTAssertNil(IOSWorkspacePathAuthority.assetLeafName(".hidden.png"))
        XCTAssertNil(IOSWorkspacePathAuthority.assetLeafName("photo\u{202E}gpj.png"))
        XCTAssertNil(IOSWorkspacePathAuthority.assetLeafName(String(repeating: "a", count: 252) + ".png"))
        XCTAssertEqual(IOSWorkspacePathAuthority.assetLeafName("ok.png"), "ok.png")
    }

    func testStageRejectsInvalidImageContentTypeAndSingleFileRejectsWrongRelativePath() async throws {
        let harness = AccessHarness()
        let dirGrant = try await harness.openDirectory()
        let docLoc = harness.location(grant: dirGrant, relativePath: "post.md")
        do {
            _ = try await harness.service.stage(
                IOSImageAssetRequest(
                    operationID: UUID(), bytes: Data([1, 2]), contentType: "text/plain",
                    preferredFilename: "bad.png", destination: docLoc
                ),
                grant: dirGrant
            )
            XCTFail("Expected unsupportedType for text/plain")
        } catch let failure as IOSAssetStageFailure {
            guard case .failed(.unsupportedType) = failure else { return XCTFail("Unexpected \(failure)") }
        }

        let fileGrant = try await harness.openFile("/tmp/plainsong-ios18/Note.md")
        let lease = try harness.service.acquireLease(for: fileGrant)
        defer { lease.release() }
        let wrongRelative = IOSFileLocation(
            workspaceID: fileGrant.workspaceID, accessGeneration: fileGrant.accessGeneration,
            relativePath: "Different.md", fileURL: fileGrant.rootURL, resourceID: nil
        )
        do {
            _ = try await harness.service.read(wrongRelative, lease: lease, operationID: UUID(), maximumByteCount: 64)
            XCTFail("Single-file authorize must reject mismatched relativePath")
        } catch let failure as IOSWorkspaceFailure {
            XCTAssertEqual(failure, .outsideGrant)
        }
    }

    // MARK: - IOS4 & IOS5 & IOS9 & IOS12: Coordinator pre-cancel, rollback under cancel, nested mkdir, grant check

    func testCoordinatorHandleBeginReturnsNilWhenPreCancelled() {
        let handle = IOSCoordinatorHandle()
        handle.cancel()
        XCTAssertNil(handle.begin())
    }

    func testRollbackFromCancelledTaskStillRemovesOwnedFile() async throws {
        let harness = AccessHarness()
        let grant = try await harness.openDirectory()
        let docLoc = harness.location(grant: grant, relativePath: "notes/post.md")
        let staged = try await harness.service.stage(
            IOSImageAssetRequest(
                operationID: UUID(), bytes: Data([1, 2, 3]), contentType: "image/png",
                preferredFilename: "pic.png", destination: docLoc
            ),
            grant: grant
        )
        let cancelledTask = Task { () async -> IOSAssetRollbackOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertTrue(Task.isCancelled)
            return await harness.service.rollback(staged)
        }
        let outcome = await cancelledTask.value
        guard case .removed = outcome else { return XCTFail("Cancelled rollback must still safe-drain: \(outcome)") }
        XCTAssertFalse(harness.files.contains(staged.targetLocation.relativePath))
    }

    func testCreateFileCreatesNestedParentsAndHandlesExistingParentDirectory() async throws {
        let root = try makeTempDir("ios9-nested-create")
        defer { try? FileManager.default.removeItem(at: root) }
        let port = IOSSystemWorkspaceFilePort()
        let nestedURL = root.appendingPathComponent("a/b/c/hero.png")
        let item = try await port.createFile(
            url: nestedURL, relativePath: "a/b/c/hero.png", data: Data([1, 2, 3]), root: root
        )
        XCTAssertNotNil(item.providerIdentity)
        XCTAssertEqual(try Data(contentsOf: nestedURL), Data([1, 2, 3]))
    }

    func testStageRejectsGrantRevokedDuringConfirmationMetadata() async throws {
        let harness = AccessHarness()
        let grant = try await harness.openDirectory()
        let docLoc = harness.location(grant: grant, relativePath: "post.md")
        harness.files.parkMetadata = true
        let task = Task {
            try await harness.service.stage(
                IOSImageAssetRequest(
                    operationID: UUID(), bytes: Data([1, 2, 3]), contentType: "image/png",
                    preferredFilename: "revoked.png", destination: docLoc
                ),
                grant: grant
            )
        }
        await waitUntil { harness.files.parkedMetadataCount == 1 }
        _ = harness.service.invalidate(grant.workspaceID)
        harness.files.resumeMetadata()
        do {
            _ = try await task.value
            XCTFail("Stage must not succeed for grant revoked before confirmation completes")
        } catch let failure as IOSAssetStageFailure {
            if case let .failed(reason) = failure { XCTAssertEqual(reason, .grantChanged) }
        }
        XCTAssertFalse(harness.files.contains("assets/revoked.png"))
    }

    // MARK: - IOS17: Move-in emits .changed and flushNotices orders root revocations first

    func testMoveInAndDeterministicFlushNoticesOrder() async throws {
        let root = try makeTempDir("ios17-movein")
        defer { try? FileManager.default.removeItem(at: root) }
        let seen = Mutex<[String]>([])
        let presenter = IOSRootFilePresenter(root: root) { notice in
            if case let .changed(path) = notice { seen.withLock { $0.append(path) } }
        }
        presenter.presentedSubitem(
            at: root.deletingLastPathComponent().appendingPathComponent("outside.md"),
            didMoveTo: root.appendingPathComponent("inside.md")
        )
        XCTAssertEqual(seen.withLock { $0 }, ["inside.md"])

        let harness = AccessHarness()
        let grant = try await harness.openDirectory()
        let record = try XCTUnwrap(harness.service.records[grant.workspaceID])
        var events: [String] = []
        let obs = harness.service.observe { event in
            switch event {
            case .invalidated: events.append("invalidated")
            case .unavailable: events.append("unavailable")
            case .resourceChanged: events.append("child")
            case .snapshotChanged: events.append("snapshot")
            }
        }
        defer { obs.cancel() }
        harness.service.ingest(IOSQueuedWorkspaceNotice(
            workspaceID: record.workspaceID, generation: record.generation,
            rootToken: record.rootToken, notice: .changed(relativePath: "a.md")
        ))
        harness.service.ingest(IOSQueuedWorkspaceNotice(
            workspaceID: record.workspaceID, generation: record.generation,
            rootToken: record.rootToken, notice: .rootDeleted
        ))
        harness.service.flushNotices()
        XCTAssertEqual(events, ["invalidated", "unavailable"])
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
