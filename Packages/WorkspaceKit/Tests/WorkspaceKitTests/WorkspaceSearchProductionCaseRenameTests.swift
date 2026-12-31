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
        try FileManager.default.moveItem(
            at: root,
            to: fixture.mountPoint.appendingPathComponent("WORKSPACE", isDirectory: true)
        )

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
