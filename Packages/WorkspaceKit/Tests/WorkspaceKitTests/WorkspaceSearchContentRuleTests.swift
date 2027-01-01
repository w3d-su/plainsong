import Darwin
import MarkdownCore
@testable import WorkspaceKit
import XCTest

/// Which files a workspace search reads, and what it reports about their text.
final class WorkspaceSearchContentRuleTests: XCTestCase {
    /// A folder search may not skip a file in which Foundation finds the query.
    func testCaseInsensitiveASCIIQueriesFindWhatFoundationFindsInOtherScripts() async throws {
        let texts = ["西元２０２４年", "第①章", "ﬁnal draft", "100 \u{212A}", "無關", "二〇二六年", "步驟 ❶", "٢٠٢٤", "2024 final K"]
        let paths = texts.indices.map { "\($0).md" }
        let root = try makeRoot(Dictionary(uniqueKeysWithValues: zip(paths, texts)))
        for pattern in ["2024", "1", "final", "K", "0"] {
            let expected = zip(paths, texts).filter {
                ($0.1 as NSString).range(of: pattern, options: .caseInsensitive).location != NSNotFound
            }
            XCTAssertGreaterThan(expected.count, 1, pattern)
            let query = TextSearchQuery(pattern: pattern, caseSensitivity: .insensitive)
            let request = try makeRequest(root: root, paths: paths, query: query)
            try await WorkspaceSearchService().assertSearch(request, searched: paths.count, matching: expected.map(\.0))
        }
    }

    func testUppercaseQueryMatchesLowercaseOnlyInInsensitiveMode() async throws {
        let root = try makeRoot(["post.md": "k"])
        let service = WorkspaceSearchService()
        let smart = TextSearchQuery(pattern: "K", caseSensitivity: .smart)
        let insensitive = TextSearchQuery(pattern: "K", caseSensitivity: .insensitive)
        let smartRequest = try makeRequest(root: root, paths: ["post.md"], query: smart)
        let insensitiveRequest = try makeRequest(root: root, paths: ["post.md"], query: insensitive)

        try await service.assertSearch(smartRequest, searched: 1, matching: [])
        try await service.assertSearch(insensitiveRequest, searched: 1, matching: ["post.md"])
    }

    /// Opening a result compares its fingerprint with the loaded text, which has no byte order mark.
    func testFingerprintOfAFileWithAByteOrderMarkIsThatOfItsText() async throws {
        let root = try makeRoot(["post.md": "\u{FEFF}# needle\n"])
        let request = try makeRequest(root: root, paths: ["post.md"])
        let (results, _) = try await WorkspaceSearchService().assertSearch(request, searched: 1, matching: ["post.md"])
        let opened = try MarkdownFileStore().load(url: root.appendingPathComponent("post.md"))
        XCTAssertEqual(results.map(\.contentFingerprint), [WorkspaceSearchContentFingerprint(text: opened.text)])
    }

    func testOneFileOverTheQueryLimitMarksTheWholeSearchAsTruncated() async throws {
        let root = try makeRoot(["a.md": "needle needle needle needle"])
        let limits = WorkspaceSearchLimits(maximumMatchesPerFile: 2, maximumMatchesPerQuery: 2)
        let request = try makeRequest(root: root, paths: ["a.md"], limits: limits)
        let (_, summary) = try await WorkspaceSearchService().assertSearch(request, searched: 1, matching: ["a.md"])
        XCTAssertEqual(summary.totalEmittedMatchCount, 2)
        XCTAssertEqual(summary.truncatedFilePaths, ["a.md"])
        XCTAssertTrue(summary.isGloballyTruncated)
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
        let request = try makeRequest(root: root, paths: ["a.md", "pipe.md"])
        try await WorkspaceSearchService().assertSearch(
            request,
            searched: 1,
            matching: ["a.md"],
            skipped: [.init(relativePath: "pipe.md", reason: .unsupportedPhysicalFileKind)]
        )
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
        root: URL,
        paths: [String],
        query: TextSearchQuery = .init(pattern: "needle"),
        limits: WorkspaceSearchLimits = .init()
    ) throws -> WorkspaceSearchRequest {
        try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            rootIdentity: "content-rule-root",
            snapshot: WorkspaceFileSnapshot(entries: paths.map {
                .init(relativePath: $0, kind: .markdown, identity: $0, contentModificationDate: nil)
            }),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: query,
            limits: limits
        )
    }
}

extension WorkspaceSearchService {
    /// Shared by the content and repeated-query tests. An empty result is meaningful only after a completed search.
    @discardableResult
    func assertSearch(
        _ request: WorkspaceSearchRequest,
        searched: Int,
        matching expectedPaths: [String],
        skipped expectedSkips: [WorkspaceSearchSkippedFile] = [],
        ignored: Int = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (results: [WorkspaceSearchFileResult], summary: WorkspaceSearchSummary) {
        var results: [WorkspaceSearchFileResult] = []
        var skips: [WorkspaceSearchSkippedFile] = []
        var completion: WorkspaceSearchSummary?
        for await event in events(for: request) {
            XCTAssertNil(completion, "Event after completion: \(event)", file: file, line: line)
            switch event {
            case let .fileResult(_, result):
                XCTAssertFalse(result.matches.isEmpty, result.relativePath, file: file, line: line)
                results.append(result)
            case let .skippedFile(_, skip):
                skips.append(skip)
            case let .completed(_, summary):
                completion = summary
            case .failed, .validationFailure:
                XCTFail("Unexpected search failure: \(event)", file: file, line: line)
            case .progress:
                break
            }
        }
        let summary = try XCTUnwrap(completion, "Missing search completion", file: file, line: line)
        XCTAssertEqual(results.map(\.relativePath), expectedPaths, request.query.pattern, file: file, line: line)
        XCTAssertEqual(summary.candidateFileCount, searched + ignored + expectedSkips.count, file: file, line: line)
        XCTAssertEqual(summary.searchedFileCount, searched, file: file, line: line)
        XCTAssertEqual(summary.ignoredFileCount, ignored, file: file, line: line)
        XCTAssertEqual(summary.skippedFileCount, expectedSkips.count, file: file, line: line)
        XCTAssertEqual(skips, expectedSkips, file: file, line: line)
        XCTAssertEqual(summary.skippedFiles, expectedSkips, file: file, line: line)
        let matchCount = results.reduce(0) { $0 + $1.matches.count }
        XCTAssertEqual(summary.totalEmittedMatchCount, matchCount, file: file, line: line)
        return (results, summary)
    }
}
