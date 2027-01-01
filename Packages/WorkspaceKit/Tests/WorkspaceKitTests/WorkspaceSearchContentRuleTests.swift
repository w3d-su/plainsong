import Darwin
import MarkdownCore
@testable import WorkspaceKit
import XCTest

/// Which files a workspace search reads, and what it reports about their text.
final class WorkspaceSearchContentRuleTests: XCTestCase {
    /// A folder search may not skip a file in which Foundation finds the query.
    func testASCIIQueriesFindWhatFoundationFindsInOtherScripts() async throws {
        let texts = ["西元２０２４年", "第①章", "ﬁnal draft", "100 \u{212A}", "無關", "二〇二六年", "步驟 ❶", "٢٠٢٤", "2024 final K"]
        let paths = texts.indices.map { "\($0).md" }
        let root = try makeRoot(Dictionary(uniqueKeysWithValues: zip(paths, texts)))
        for query in ["2024", "1", "final", "K", "0"] {
            let expected = zip(paths, texts).filter {
                ($0.1 as NSString).range(of: query, options: .caseInsensitive).location != NSNotFound
            }
            XCTAssertGreaterThan(expected.count, 1, query)
            let found = try await matchedPaths(
                WorkspaceSearchService(), makeRequest(root: root, paths: paths, query: query)
            )
            XCTAssertEqual(found, expected.map(\.0), query)
        }
    }

    func testAByteOrderMarkBeforeTheFirstIgnoreRuleIsNotPartOfIt() async throws {
        let root = try makeRoot(["draft.md": "needle", "keep.md": "needle", ".gitignore": "\u{FEFF}draft.md\n"])
        let request = try makeRequest(root: root, paths: ["draft.md", "keep.md"])
        let found = await matchedPaths(WorkspaceSearchService(), request)
        XCTAssertEqual(found, ["keep.md"])
    }

    /// Opening a result compares its fingerprint with the loaded text, which has no byte order mark.
    func testFingerprintOfAFileWithAByteOrderMarkIsThatOfItsText() async throws {
        let root = try makeRoot(["post.md": "\u{FEFF}# needle\n"])
        var fingerprints: [WorkspaceSearchContentFingerprint] = []
        for await event in try WorkspaceSearchService().events(for: makeRequest(root: root, paths: ["post.md"])) {
            if case let .fileResult(_, result) = event { fingerprints.append(result.contentFingerprint) }
        }
        let opened = try MarkdownFileStore().load(url: root.appendingPathComponent("post.md"))
        XCTAssertEqual(fingerprints, [WorkspaceSearchContentFingerprint(text: opened.text)])
    }

    func testOneFileOverTheQueryLimitMarksTheWholeSearchAsTruncated() async throws {
        let root = try makeRoot(["a.md": "needle needle needle needle"])
        let limits = WorkspaceSearchLimits(maximumMatchesPerFile: 2, maximumMatchesPerQuery: 2)
        let request = try makeRequest(root: root, paths: ["a.md"], limits: limits)
        var summary: WorkspaceSearchSummary?
        for await event in WorkspaceSearchService().events(for: request) {
            if case let .completed(_, value) = event { summary = value }
        }
        XCTAssertEqual(summary?.totalEmittedMatchCount, 2)
        XCTAssertEqual(summary?.truncatedFilePaths, ["a.md"])
        XCTAssertEqual(summary?.isGloballyTruncated, true)
    }

    /// Opening a pipe for reading waits for a writer.
    func testANamedPipeIsSkippedWithoutWaiting() async throws {
        let root = try makeRoot(["a.md": "needle"])
        let pipe = root.appendingPathComponent("pipe.md").path
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        let start = ContinuousClock.now
        // Ends a search that does wait, so that the test fails instead of hanging.
        let writer = Task.detached {
            try await Task.sleep(for: .seconds(10))
            Darwin.close(Darwin.open(pipe, O_WRONLY | O_NONBLOCK))
        }
        defer { writer.cancel() }
        let found = try await matchedPaths(
            WorkspaceSearchService(), makeRequest(root: root, paths: ["a.md", "pipe.md"])
        )
        XCTAssertEqual(found, ["a.md"])
        XCTAssertLessThan(start.duration(to: .now), .seconds(10))
    }

    // MARK: - Support

    private func makeRoot(_ files: [String: String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSearchContentRuleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for (path, text) in files {
            try Data(text.utf8).write(to: url.appendingPathComponent(path))
        }
        return url
    }

    private func makeRequest(
        root: URL, paths: [String], query: String = "needle", limits: WorkspaceSearchLimits = .init()
    ) throws -> WorkspaceSearchRequest {
        try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            rootIdentity: "content-rule-root",
            snapshot: WorkspaceFileSnapshot(entries: paths.map {
                .init(relativePath: $0, kind: .markdown, identity: $0, contentModificationDate: nil)
            }),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: query),
            limits: limits
        )
    }

    private func matchedPaths(_ service: WorkspaceSearchService, _ request: WorkspaceSearchRequest) async -> [String] {
        var paths: [String] = []
        for await event in service.events(for: request) {
            if case let .fileResult(_, result) = event { paths.append(result.relativePath) }
        }
        return paths
    }
}
