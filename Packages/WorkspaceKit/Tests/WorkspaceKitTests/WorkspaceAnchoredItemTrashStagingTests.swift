@testable import WorkspaceKit
import XCTest

/// The item keeps its own name in the Trash: it is staged under its literal leaf inside a
/// hidden root-level staging directory, which is removed once its slot is empty
/// (docs/decisions/2026-12-02-trash-staging-keeps-item-name.md).
final class WorkspaceAnchoredItemTrashStagingTests: XCTestCase {
    func testTrashKeepsLiteralNonASCIILeafSpelling() async throws {
        let fixture = try TrashFixture()
        let decomposedName = "Cafe\u{301} notes.md"
        let source = try fixture.makeFile(decomposedName, text: "post")
        let expectation = try WorkspaceNoFollowItemInspector.inspect(at: source)
        let recycler = ControlledRecycler(trashRoot: fixture.trashRoot)
        let operations = WorkspaceFileOperations(recycler: recycler)
        let stagingPlan = try operations.makeTrashStagingPlan(for: source)

        let outcome = await operations.trash(
            source,
            expecting: expectation,
            sourceParentExpectation: fixture.authority.directoryMutationExpectation,
            stagingPlan: stagingPlan
        )

        guard case let .trashed(result) = outcome else {
            return XCTFail("Expected proven Trash result, got \(outcome)")
        }
        XCTAssertTrue(
            stagingPlan.stagingLocation.relativePath.utf8.reversed()
                .starts(with: decomposedName.utf8.reversed())
        )
        XCTAssertEqual(result.stagingCleanupState, .removed)
        XCTAssertEqual(try fixture.noFollowExpectation(at: result.trashURL), expectation)
        XCTAssertFalse(try fixture.hasTrashStagingDirectory())
    }

    func testDirectoryTrashKeepsFolderNameAndContents() async throws {
        let fixture = try TrashFixture()
        let folder = try fixture.location("drafts")
        try FileManager.default.createDirectory(at: folder.fileURL, withIntermediateDirectories: false)
        _ = try fixture.makeFile("drafts/post.md", text: "post")
        let expectation = try WorkspaceNoFollowItemInspector.inspect(at: folder)
        let recycler = ControlledRecycler(trashRoot: fixture.trashRoot)
        let operations = WorkspaceFileOperations(recycler: recycler)
        let stagingPlan = try operations.makeTrashStagingPlan(for: folder)

        let outcome = await operations.trash(
            folder,
            expecting: expectation,
            sourceParentExpectation: fixture.authority.directoryMutationExpectation,
            stagingPlan: stagingPlan
        )

        guard case let .trashed(result) = outcome else {
            return XCTFail("Expected proven folder Trash, got \(outcome)")
        }
        XCTAssertEqual(result.trashURL.lastPathComponent, "drafts")
        XCTAssertEqual(
            try String(
                contentsOf: result.trashURL.appendingPathComponent("post.md"),
                encoding: .utf8
            ),
            "post"
        )
        XCTAssertEqual(result.stagingCleanupState, .removed)
        XCTAssertFalse(try fixture.hasTrashStagingDirectory())
    }

    func testTrashedItemLeavesStagingDirectoryThatGainedAnEntry() async throws {
        let fixture = try TrashFixture()
        let source = try fixture.makeFile("post.md", text: "post")
        let expectation = try WorkspaceNoFollowItemInspector.inspect(at: source)
        let recycler = ControlledRecycler(
            trashRoot: fixture.trashRoot,
            addsStrayEntryToStagingDirectory: true
        )
        let operations = WorkspaceFileOperations(recycler: recycler)
        let stagingPlan = try operations.makeTrashStagingPlan(for: source)

        let outcome = await operations.trash(
            source,
            expecting: expectation,
            sourceParentExpectation: fixture.authority.directoryMutationExpectation,
            stagingPlan: stagingPlan
        )

        guard case let .trashed(result) = outcome else {
            return XCTFail("Expected proven Trash result, got \(outcome)")
        }
        XCTAssertEqual(result.trashURL.lastPathComponent, "post.md")
        XCTAssertEqual(
            result.stagingCleanupState,
            .removalIndeterminate(stagingPlan.stagingLocation)
        )
        XCTAssertEqual(
            try String(
                contentsOf: stagingPlan.stagingDirectoryLocation.fileURL
                    .appendingPathComponent(".DS_Store"),
                encoding: .utf8
            ),
            "stray"
        )
    }

    func testRecoveryRestoresNestedStagedEntryAndRemovesEmptiedStagingDirectory() async throws {
        let fixture = try TrashFixture()
        let source = try fixture.makeFile("post.md", text: "post")
        let expectation = try WorkspaceNoFollowItemInspector.inspect(at: source)
        let recycler = ControlledRecycler(trashRoot: fixture.trashRoot, failure: RecyclerError.rejected)
        let operations = WorkspaceFileOperations(recycler: recycler)
        let stagingPlan = try operations.makeTrashStagingPlan(for: source)
        let outcome = await operations.trash(
            source,
            expecting: expectation,
            sourceParentExpectation: fixture.authority.directoryMutationExpectation,
            stagingPlan: stagingPlan
        )
        guard case let .trashStateIndeterminate(result) = outcome,
              let stagedLocation = result.recoveryLocation
        else {
            return XCTFail("Expected retained staged entry, got \(outcome)")
        }
        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.stagingDirectory(containing: stagedLocation),
            stagingPlan.stagingDirectoryLocation
        )
        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: stagedLocation),
            .removalIndeterminate(stagedLocation),
            "A staging directory that still holds the item must stay"
        )

        let retained = try WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation(
            for: stagedLocation
        )
        XCTAssertEqual(retained.relativePath, "post.md")
        let stagingDirectoryExpectation = try WorkspaceNoFollowItemInspector.inspectParent(
            of: stagedLocation
        )
        let restore = WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: retained,
            to: source,
            expecting: expectation,
            sourceParentExpectation: stagingDirectoryExpectation,
            destinationParentExpectation: fixture.authority.directoryMutationExpectation
        )
        guard case .movedAndDurable = restore else {
            return XCTFail("Expected the staged entry to return to its source, got \(restore)")
        }
        XCTAssertEqual(try WorkspaceNoFollowItemInspector.inspect(at: source), expectation)
        XCTAssertTrue(try fixture.hasTrashStagingDirectory())

        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: stagedLocation),
            .removed
        )
        XCTAssertFalse(try fixture.hasTrashStagingDirectory())
        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: stagedLocation),
            .removed,
            "Removal is idempotent once the directory is gone"
        )
    }

    /// Cleanup follows a namespace change that already happened. A Trash whose task is
    /// cancelled while the recycler finishes must still remove the emptied staging directory
    /// rather than strand it and report a cleanup.
    func testCancelledTrashStillRemovesTheEmptiedStagingDirectory() async throws {
        let fixture = try TrashFixture()
        let source = try fixture.makeFile("post.md", text: "post")
        let expectation = try WorkspaceNoFollowItemInspector.inspect(at: source)
        let stagingPlan = try WorkspaceAnchoredItemTrasher.makeStagingPlan(for: source)
        let sourceParentExpectation = fixture.authority.directoryMutationExpectation
        let trashRoot = fixture.trashRoot

        let outcome = await Task {
            await WorkspaceFileOperations(
                recycler: TaskCancellingRecycler(trashRoot: trashRoot)
            ).trash(
                source,
                expecting: expectation,
                sourceParentExpectation: sourceParentExpectation,
                stagingPlan: stagingPlan
            )
        }.value

        XCTAssertEqual(outcome.stagingCleanupState, .removed, "\(outcome)")
        XCTAssertFalse(try fixture.hasTrashStagingDirectory())
        XCTAssertEqual(
            try fixture.noFollowExpectation(at: trashRoot.appendingPathComponent("post.md")),
            expectation
        )
    }

    func testSingleEntryStagingFromEarlierJournalsNeedsNoDirectoryCleanup() throws {
        let fixture = try TrashFixture()
        let legacyStaged = try fixture.makeFile(
            ".plainsong-trash-\(UUID().uuidString.lowercased())",
            text: "post"
        )

        XCTAssertNil(WorkspaceAnchoredItemTrasher.stagingDirectory(containing: legacyStaged))
        XCTAssertEqual(
            try WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation(for: legacyStaged),
            legacyStaged
        )
        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: legacyStaged),
            .notCreated
        )
        XCTAssertEqual(try String(contentsOf: legacyStaged.fileURL, encoding: .utf8), "post")
    }

    func testEmptyDirectoryCleanupIgnoresOrdinaryWorkspaceFolders() throws {
        let fixture = try TrashFixture()
        let folder = try fixture.location("posts")
        try FileManager.default.createDirectory(at: folder.fileURL, withIntermediateDirectories: false)
        let missingChild = try fixture.location("posts/draft.md")

        XCTAssertNil(WorkspaceAnchoredItemTrasher.stagingDirectory(containing: missingChild))
        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: missingChild),
            .notCreated
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.fileURL.path))
    }

    func testRetainedStagedEntryRejectsStagingDirectoryReplacedBySymbolicLink() throws {
        let fixture = try TrashFixture()
        let name = ".plainsong-trash-\(UUID().uuidString.lowercased())"
        let elsewhere = fixture.trashRoot.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try "post".write(
            to: elsewhere.appendingPathComponent("post.md"),
            atomically: false,
            encoding: .utf8
        )
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent(name),
            withDestinationURL: elsewhere
        )
        let stagedLocation = try fixture.location("\(name)/post.md")

        XCTAssertThrowsError(
            try WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation(for: stagedLocation)
        )
        XCTAssertEqual(
            WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: stagedLocation),
            .removalIndeterminate(stagedLocation)
        )
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: elsewhere.appendingPathComponent("post.md").path
        ))
    }
}

/// Moves each item into the fake Trash, then cancels the task awaiting it, as a Trash task
/// cancelled while `FileManager.trashItem` finishes would be.
private final class TaskCancellingRecycler: WorkspaceItemRecycling, @unchecked Sendable {
    private let trashRoot: URL

    init(trashRoot: URL) {
        self.trashRoot = trashRoot
    }

    func recycle(_ requests: [WorkspaceItemRecycleRequest]) async throws -> [UUID: URL] {
        var results: [UUID: URL] = [:]
        for request in requests {
            let destination = trashRoot.appendingPathComponent(
                request.lexicalURL.lastPathComponent
            )
            try FileManager.default.moveItem(at: request.resolvedFileURL(), to: destination)
            results[request.id] = destination
        }
        withUnsafeCurrentTask { $0?.cancel() }
        return results
    }
}

private extension WorkspaceItemTrashOutcome {
    var stagingCleanupState: WorkspaceTrashStagingCleanupState {
        switch self {
        case let .notTrashed(item): item.stagingCleanupState
        case let .trashed(item): item.stagingCleanupState
        case let .trashStateIndeterminate(item): item.stagingCleanupState
        }
    }
}
