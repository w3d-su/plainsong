import Darwin
import Foundation
import MarkdownCore
@testable import WorkspaceKit
import XCTest

final class WorkspaceSearchProductionCaseRenameTests: XCTestCase {
    func testProductionServiceSearchesSnapshotAfterRootCaseOnlyRenameAndRepeats() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["PLAINSONG_RUN_WORKSPACE_SEARCH_CASE_RENAME_PROBE"] == "1",
            "Set PLAINSONG_RUN_WORKSPACE_SEARCH_CASE_RENAME_PROBE=1 to mount a case-insensitive APFS volume."
        )
        let fixture = try makeCaseInsensitiveFixture()
        try await checkRenamedCandidates(in: WholePathTree(parent: fixture.mountPoint.path + "/candidates"))
        let root = fixture.mountPoint.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try "needle in the renamed root".write(
            to: root.appendingPathComponent("post.md"),
            atomically: true,
            encoding: .utf8
        )

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(
            root: root
        )
        try WholePathTree.check(rename(root.path, fixture.mountPoint.path + "/WORKSPACE"), "root")

        let request = WorkspaceSearchRequest(
            rootAuthority: capture.rootAuthority,
            snapshot: capture.snapshot,
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
        )
        let service = WorkspaceSearchService()

        let firstRun = await collectEvents(from: service, request: request)
        let secondRun = await collectEvents(from: service, request: request)

        for events in [firstRun, secondRun] {
            XCTAssertEqual(fileResults(in: events).map(\.relativePath), ["post.md"])
            XCTAssertTrue(skippedFiles(in: events).isEmpty)
            XCTAssertEqual(completedSummary(in: events)?.searchedFileCount, 1)
            XCTAssertEqual(completedSummary(in: events)?.skippedFileCount, 0)
            XCTAssertEqual(completedSummary(in: events)?.readInstrumentation.diskReadCount, 1)
            XCTAssertFalse(events.contains { event in
                if case .failed = event { return true }
                return false
            })
        }
    }

    func testCurrentSpellingControlsIgnoreRulesOverlayAndAliasDeduplication() async throws {
        let tree = try makeWholePathTree()
        try XCTSkipUnless(access(tree.parent + "/WORKSPACE", F_OK) == 0, "Requires a case-insensitive filesystem")
        try await checkRenamedCandidates(in: tree)
    }

    private func checkRenamedCandidates(in tree: WholePathTree) async throws {
        try tree.write("needle on disk", to: "nested/post.md")
        try tree.write("needle on disk", to: "target.md")
        try tree.write("/nested/Post.md\n", to: ".gitignore")
        try WholePathTree.check(symlink("target.md", tree.path("alias.md")), "alias")
        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(
            root: URL(fileURLWithPath: tree.root, isDirectory: true)
        )
        let paths = capture.snapshot.entries.map(\.relativePath)
        XCTAssertTrue(paths.contains("alias.md"))
        XCTAssertTrue(paths.contains("target.md"))
        XCTAssertTrue(paths.contains("nested/post.md"))
        let target = try capture.rootAuthority.location(relativePath: "target.md")
        let identity = try WorkspaceAnchoredFileSystem.validateWholePath(target).identity
        let overlay = WorkspaceSearchOverlay(
            retaining: WorkspaceSearchFileAuthority(location: target, identity: identity),
            text: "unsaved needle"
        )
        try WholePathTree.check(rename(tree.root, tree.parent + "/WORKSPACE"), "root")
        try WholePathTree.check(rename(tree.path("nested/post.md"), tree.path("nested/Post.md")), "ignored")
        try WholePathTree.check(rename(tree.path("target.md"), tree.path("Target.md")), "target")

        // The renamed child needs a canonical lookup inside a searchable, unlistable folder.
        let folder = tree.path("nested")
        try WholePathTree.check(chmod(folder, 0o111), "search-only parent")
        defer { XCTAssertEqual(chmod(folder, 0o755), 0) }

        try await checkSearchResults(capture: capture, overlay: overlay, identity: identity)
    }

    private func checkSearchResults(
        capture: WorkspaceDirectorySnapshotCapture,
        overlay: WorkspaceSearchOverlay,
        identity: WorkspaceFileSystemIdentity
    ) async throws {
        // The target can also be missing from the snapshot while its alias is listed.
        let withoutTarget = WorkspaceFileSnapshot(entries: capture.snapshot.entries.filter {
            $0.relativePath != "target.md"
        })
        for snapshot in [capture.snapshot, withoutTarget] {
            let request = try WorkspaceSearchRequest(
                rootAuthority: capture.rootAuthority,
                snapshot: snapshot,
                workspaceGeneration: 1,
                queryGeneration: 1,
                query: TextSearchQuery(pattern: "needle"),
                dirtyOverlays: WorkspaceSearchOverlayCollection([overlay])
            )
            let events = await collectEvents(from: WorkspaceSearchService(), request: request)
            let results = fileResults(in: events)
            let summary = try XCTUnwrap(completedSummary(in: events))
            XCTAssertEqual(results.map(\.relativePath), ["Target.md"])
            XCTAssertEqual(results.first?.contentFingerprint, WorkspaceSearchContentFingerprint(text: overlay.text))
            XCTAssertEqual(results.first?.fileAuthority?.identity, identity)
            XCTAssertEqual(results.first?.fileAuthority?.location.rootAuthority, capture.rootAuthority)
            XCTAssertEqual(summary.candidateFileCount, 2)
            XCTAssertEqual(summary.ignoredFileCount, 1)
            XCTAssertEqual(summary.searchedFileCount, 1)
            XCTAssertEqual(summary.skippedFileCount, 0)
            XCTAssertEqual(summary.readInstrumentation.diskReadCount, 0)
        }
    }

    private struct CaseInsensitiveFixture {
        let mountPoint: URL
    }

    private func makeCaseInsensitiveFixture() throws -> CaseInsensitiveFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSearchCaseRenameProbe")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let image = base.appendingPathComponent("workspace-search.dmg")
        let mountPoint = base.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        try Self.hdiutil([
            "create", "-quiet", "-size", "64m", "-fs", "APFS",
            "-volname", "PlainsongWorkspaceSearchProbe", image.path,
        ])
        try Self.hdiutil([
            "attach", "-quiet", "-nobrowse", "-mountpoint", mountPoint.path, image.path,
        ])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: base)
        }
        addTeardownBlock {
            try? Self.hdiutil(["detach", "-quiet", "-force", mountPoint.path])
        }
        return CaseInsensitiveFixture(mountPoint: mountPoint)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
    }

    private func collectEvents(
        from service: WorkspaceSearchService,
        request: WorkspaceSearchRequest
    ) async -> [WorkspaceSearchEvent] {
        var events: [WorkspaceSearchEvent] = []
        for await event in service.events(for: request) {
            events.append(event)
        }
        return events
    }

    private func fileResults(in events: [WorkspaceSearchEvent]) -> [WorkspaceSearchFileResult] {
        events.compactMap { event in
            guard case let .fileResult(_, result) = event else { return nil }
            return result
        }
    }

    private func skippedFiles(in events: [WorkspaceSearchEvent]) -> [WorkspaceSearchSkippedFile] {
        events.compactMap { event in
            guard case let .skippedFile(_, skippedFile) = event else { return nil }
            return skippedFile
        }
    }

    private func completedSummary(in events: [WorkspaceSearchEvent]) -> WorkspaceSearchSummary? {
        let summaries: [WorkspaceSearchSummary] = events.compactMap {
            (event: WorkspaceSearchEvent) -> WorkspaceSearchSummary? in
            guard case let .completed(_, summary) = event else { return nil }
            return summary
        }
        return summaries.last
    }
}
