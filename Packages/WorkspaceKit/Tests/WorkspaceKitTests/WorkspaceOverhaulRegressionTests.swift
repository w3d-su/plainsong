import CoreGraphics
import CoreServices
import Darwin
import Foundation
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers
@testable import WorkspaceKit
import XCTest

final class WorkspaceOverhaulRegressionTests: XCTestCase {
    // MARK: - Search Ignore & Pipeline Bugs (WK1, WK2, WK3, WK11, WK12, WK13)

    func testGitignoreDirectoryNegationDoesNotUnignoreArbitraryDescendants() async throws {
        let root = try makeTemporaryDirectory()
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "*.md\n!docs/\n!docs/keep.md\n".write(
            to: root.appendingPathComponent(".gitignore"),
            atomically: true,
            encoding: .utf8
        )
        try "needle".write(to: docs.appendingPathComponent("keep.md"), atomically: true, encoding: .utf8)
        try "needle".write(to: docs.appendingPathComponent("secret.md"), atomically: true, encoding: .utf8)

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)
        let request = WorkspaceSearchRequest(
            rootAuthority: capture.rootAuthority,
            snapshot: capture.snapshot,
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
        )
        let events = await collectSearchEvents(WorkspaceSearchService(), request: request)
        XCTAssertEqual(fileResults(in: events).map(\.relativePath), ["docs/keep.md"])
    }

    func testGitignoreStripsUTF8BOMBeforeRuleOne() async throws {
        let root = try makeTemporaryDirectory()
        let drafts = root.appendingPathComponent("drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        try "\u{FEFF}drafts/\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "needle".write(to: drafts.appendingPathComponent("skip.md"), atomically: true, encoding: .utf8)
        try "needle".write(to: root.appendingPathComponent("keep.md"), atomically: true, encoding: .utf8)

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)
        let request = WorkspaceSearchRequest(
            rootAuthority: capture.rootAuthority,
            snapshot: capture.snapshot,
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
        )
        let events = await collectSearchEvents(WorkspaceSearchService(), request: request)
        XCTAssertEqual(fileResults(in: events).map(\.relativePath), ["keep.md"])
    }

    func testSearchClassifiesPOSIXEINTRAsUnreadableAndENOENTAsDisappearedAndNotRegularAsUnsupported() async throws {
        let root = try makeTemporaryDirectory()
        let reader = ErrorMappingReader(errors: [
            "eintr.md": POSIXError(.EINTR),
            "enoent.md": POSIXError(.ENOENT),
            "cocoa260.md": CocoaError(.fileReadNoSuchFile),
            "fifo.md": WorkspaceSearchFileReadError.notRegularFile,
        ])
        let request = try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            snapshot: WorkspaceFileSnapshot(entries: ["cocoa260.md", "eintr.md", "enoent.md", "fifo.md"].map {
                .init(relativePath: $0, kind: .markdown, identity: $0, contentModificationDate: nil)
            }),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
        )
        let events = await collectSearchEvents(WorkspaceSearchService(reader: reader), request: request)
        let skipped = Dictionary(uniqueKeysWithValues: skippedFiles(in: events).map { ($0.relativePath, $0.reason) })
        XCTAssertEqual(skipped["eintr.md"], .unreadable)
        XCTAssertEqual(skipped["enoent.md"], .disappeared)
        XCTAssertEqual(skipped["cocoa260.md"], .disappeared)
        XCTAssertEqual(skipped["fifo.md"], .unsupportedPhysicalFileKind)
    }

    func testAFileWithMoreMatchesThanTheQueryLimitMarksGlobalTruncation() async throws {
        let root = try makeTemporaryDirectory()
        let reader = ConstantReader(text: "needle needle needle needle")
        let request = try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            snapshot: WorkspaceFileSnapshot(entries: [
                .init(relativePath: "a.md", kind: .markdown, identity: "a", contentModificationDate: nil),
            ]),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle"),
            limits: WorkspaceSearchLimits(maximumMatchesPerFile: 2, maximumMatchesPerQuery: 2)
        )
        let events = await collectSearchEvents(WorkspaceSearchService(reader: reader), request: request)
        let summary = try XCTUnwrap(completedSummary(in: events))
        XCTAssertEqual(summary.totalEmittedMatchCount, 2)
        XCTAssertEqual(summary.truncatedFilePaths, ["a.md"])
        XCTAssertTrue(summary.isGloballyTruncated)
    }

    func testDuplicateIgnoredSymlinkAliasesAreCountedOnce() async throws {
        let root = try makeTemporaryDirectory()
        let gitDir = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        let target = gitDir.appendingPathComponent("note.md")
        try "needle".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("alias1.md"),
            withDestinationURL: target
        )
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("alias2.md"),
            withDestinationURL: target
        )

        let request = try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            snapshot: WorkspaceFileSnapshot(entries: [
                .init(relativePath: "alias1.md", kind: .markdown, identity: "1", contentModificationDate: nil),
                .init(relativePath: "alias2.md", kind: .markdown, identity: "2", contentModificationDate: nil),
            ]),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
        )
        let events = await collectSearchEvents(WorkspaceSearchService(), request: request)
        let summary = try XCTUnwrap(completedSummary(in: events))
        XCTAssertEqual(summary.ignoredFileCount, 1)
    }

    // MARK: - Scanner, Watcher, Containment, Bookmarks, LRU, Completion, Thumbnails (WK4–WK22)

    /// The document stays open without a row, whether or not the tree shows all files.
    func testScannerNeverListsHiddenEntriesEvenForAnOpenDocument() async throws {
        let root = try makeTemporaryDirectory()
        let astro = root.appendingPathComponent(".astro", isDirectory: true)
        try FileManager.default.createDirectory(at: astro, withIntermediateDirectories: true)
        try "# Open".write(to: astro.appendingPathComponent("types.md"), atomically: true, encoding: .utf8)
        try "# Open".write(to: root.appendingPathComponent(".draft.md"), atomically: true, encoding: .utf8)
        try "# Visible".write(to: root.appendingPathComponent("index.md"), atomically: true, encoding: .utf8)

        for pruning in [WorkspaceScanPruning.none, .ignoredDirectories(retaining: [".astro/types.md", ".draft.md"])] {
            let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root, pruning: pruning)
            XCTAssertEqual(capture.snapshot.entries.map(\.relativePath), ["index.md"])
        }
    }

    func testScannerKeepsAByteOrderMarkThatStartsAName() async throws {
        let root = try makeTemporaryDirectory()
        let folder = root.appendingPathComponent("\u{FEFF}posts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "marked".write(to: folder.appendingPathComponent("\u{FEFF}a.md"), atomically: false, encoding: .utf8)

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)

        XCTAssertEqual(
            capture.snapshot.entries.map { Array($0.relativePath.utf8) },
            ["\u{FEFF}posts", "\u{FEFF}posts/\u{FEFF}a.md"].map { Array($0.utf8) }
        )
        let file = try capture.rootAuthority.location(relativePath: "\u{FEFF}posts/\u{FEFF}a.md")
        XCTAssertEqual(try MarkdownFileStore().loadResult(at: file).file.text, "marked")
    }

    func testEventPathFilterKeepsEventIdsWrappedAndRegularFileNamedDist() {
        let root = URL(fileURLWithPath: "/tmp/plainsong-watcher-reg", isDirectory: true)
        let filter = WorkspaceEventPathFilter(rootURL: root, pruning: .ignoredDirectories(retaining: []))
        let base = root.standardizedFileURL.path(percentEncoded: false)

        XCTAssertTrue(filter.isRelevant([
            .init(path: base + "/.git/HEAD", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)),
        ]))
        XCTAssertTrue(filter.isRelevant([
            .init(path: base + "/dist", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)),
        ]))
        XCTAssertFalse(filter.isRelevant([
            .init(path: base + "/dist/bundle.js", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)),
        ]))
    }

    func testContainmentRejectsNULBytesInSourcePath() throws {
        let root = try makeTemporaryDirectory()
        XCTAssertThrowsError(try WorkspaceRootContainment.containedURL(
            rootURL: root,
            baseDirectoryRelativePath: "",
            sourcePath: "ok.png\0/../../secret"
        )) { error in
            XCTAssertEqual(error as? WorkspaceRootContainmentError, .traversal("ok.png\0/../../secret"))
        }
    }

    func testRecentItemStoreDeduplicatesVarAndPrivateVarAliases() throws {
        let root = try makeTemporaryDirectory()
        let file = root.appendingPathComponent("note.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        let rawPath = file.path(percentEncoded: false)
        let aliasURL = rawPath.hasPrefix("/private/var/")
            ? URL(fileURLWithPath: String(rawPath.dropFirst("/private".count)))
            : file

        let suiteName = "Plainsong.RecentDedup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RecentItemStore(
            userDefaults: defaults,
            key: "recents",
            maximumItems: 5,
            resolveBookmark: { data in
                let path = String(decoding: data, as: UTF8.self)
                return .init(url: URL(fileURLWithPath: path), isStale: false)
            },
            makeBookmark: { url in Data(url.resolvingSymlinksInPath().path(percentEncoded: false).utf8) }
        )
        try store.save(file)
        try store.save(aliasURL)
        XCTAssertEqual(try store.restore().count, 1)
    }

    func testLRUPolicyDoesNotSelfEvictAccessedURLAndRelocateRejectsMissingSelf() {
        let a = URL(fileURLWithPath: "/tmp/a.md")
        let b = URL(fileURLWithPath: "/tmp/b.md")
        let missing = URL(fileURLWithPath: "/tmp/missing.md")

        var policy = WorkspaceSessionLRUPolicy(limit: 1)
        _ = policy.access(a, isDirty: false, protectedURLs: [a])
        let evictions = policy.access(b, isDirty: false, protectedURLs: [a])
        XCTAssertTrue(evictions.isEmpty)
        XCTAssertTrue(policy.warmURLsInLeastRecentOrder.contains(b))

        XCTAssertThrowsError(try policy.relocate(from: missing, to: missing)) { error in
            XCTAssertEqual(error as? WorkspaceSessionRelocationError, .sourceMissing(missing))
        }
    }

    func testCompletionSkipsFrontmatterAndCodeFenceHashesHandlesBOMAndMultilineYAML() {
        let text = """
        \u{FEFF}---
        title: Hello
        description: |
          not_a_key: inside block scalar
        tags:
          - item: not a key
        author: Davis
        ---
        # First Heading
        ```bash
        # shell comment not a heading
        ```
        ## Second Heading
        """
        XCTAssertEqual(
            CompletionWorkspaceProvider.frontmatterKeys(in: text),
            ["title", "description", "tags", "author"]
        )
        let base = CompletionWorkspaceBase(
            currentFilePath: "post.md",
            currentFileKind: .markdown,
            markdownFilePaths: ["post.md"],
            imageFilePaths: [],
            frontmatterKeys: []
        )
        let workspace = CompletionWorkspaceProvider().workspace(base: base, currentText: text)
        XCTAssertEqual(workspace.currentFileHeadingAnchors, ["#first-heading", "#second-heading"])
    }

    func testThumbnailCacheDoesNotWipeExistingEntriesForOversizedEntry() async throws {
        let root = try makeTemporaryDirectory()
        try writePNG(size: 16, to: root.appendingPathComponent("small.png"))
        try writePNG(size: 120, to: root.appendingPathComponent("huge.png"))

        // Budget fits small (16*16*4 = 1024) but NOT huge (120*120*4 = 57600).
        let provider = WorkspaceImageThumbnailProvider(defaultMaxPixelSize: 120, cacheByteBudget: 4096)
        _ = await provider.load(
            rootURL: root,
            documentDirectoryRelativePath: "",
            source: "small.png",
            hasDirectoryScope: true
        )
        _ = await provider.load(
            rootURL: root,
            documentDirectoryRelativePath: "",
            source: "huge.png",
            hasDirectoryScope: true
        )
        let statsAfterHuge = await provider.cacheStats()
        XCTAssertEqual(statsAfterHuge.entryCount, 1)

        // Small entry must still be cached as a hit!
        _ = await provider.load(
            rootURL: root,
            documentDirectoryRelativePath: "",
            source: "small.png",
            hasDirectoryScope: true
        )
        let statsAfterHit = await provider.cacheStats()
        XCTAssertEqual(statsAfterHit.hits, 1)
    }

    func testWorkspaceAnchoredSavePreservesXattrsOnReplaceWithoutPreviousContent() throws {
        let root = try makeTemporaryDirectory()
        let file = root.appendingPathComponent("post.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let attrValue = Array("plainsong-tag".utf8)
        let rc = file.path.withCString { path in
            "com.example.plainsong.test".withCString { name in
                Darwin.setxattr(path, name, attrValue, attrValue.count, 0, 0)
            }
        }
        XCTAssertEqual(rc, 0)

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let location = try authority.location(relativePath: "post.md")
        let outcome = try MarkdownFileStore().save(text: "updated", at: location, expecting: .existingOrMissing)
        guard case .committedAndDurable = outcome else {
            return XCTFail("Expected committedAndDurable, got \(outcome)")
        }

        var readBuf = [UInt8](repeating: 0, count: 64)
        let readLen = file.path.withCString { path in
            "com.example.plainsong.test".withCString { name in
                Darwin.getxattr(path, name, &readBuf, readBuf.count, 0, 0)
            }
        }
        XCTAssertEqual(readLen, attrValue.count)
        XCTAssertEqual(Array(readBuf.prefix(readLen)), attrValue)
    }

    // MARK: - Helpers

    private func collectSearchEvents(
        _ service: WorkspaceSearchService,
        request: WorkspaceSearchRequest
    ) async -> [WorkspaceSearchEvent] {
        var events: [WorkspaceSearchEvent] = []
        for await event in service.events(for: request) {
            events.append(event)
        }
        return events
    }

    private func fileResults(in events: [WorkspaceSearchEvent]) -> [WorkspaceSearchFileResult] {
        events.compactMap { if case let .fileResult(_, res) = $0 { res } else { nil } }
    }

    private func skippedFiles(in events: [WorkspaceSearchEvent]) -> [WorkspaceSearchSkippedFile] {
        events.compactMap { if case let .skippedFile(_, skip) = $0 { skip } else { nil } }
    }

    private func completedSummary(in events: [WorkspaceSearchEvent]) -> WorkspaceSearchSummary? {
        events.compactMap { if case let .completed(_, summary) = $0 { summary } else { nil } }.last
    }

    private func writePNG(size: Int, to url: URL) throws {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0, green: 0.5, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let img = try XCTUnwrap(ctx.makeImage())
        let dst = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(dst, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceOverhaulRegressionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private struct ErrorMappingReader: WorkspaceSearchFileReading {
    let errors: [String: Error]
    func readFile(at url: URL, maximumByteCount _: Int) async throws -> Data {
        if let err = errors[url.lastPathComponent] { throw err }
        throw WorkspaceSearchFileReadError.disappeared
    }

    func readFileWithAuthority(
        at location: WorkspaceFileSystemLocation,
        maximumByteCount _: Int
    ) async throws -> WorkspaceSearchFileReadResult {
        if let err = errors[location.relativePath] { throw err }
        throw WorkspaceSearchFileReadError.disappeared
    }
}

private struct ConstantReader: WorkspaceSearchFileReading {
    let text: String
    func readFile(at url: URL, maximumByteCount _: Int) async throws -> Data {
        if url.lastPathComponent == ".gitignore" || url.lastPathComponent == ".ignore" {
            throw WorkspaceSearchFileReadError.disappeared
        }
        return Data(text.utf8)
    }

    func readFileWithAuthority(
        at _: WorkspaceFileSystemLocation,
        maximumByteCount _: Int
    ) async throws -> WorkspaceSearchFileReadResult {
        WorkspaceSearchFileReadResult(data: Data(text.utf8), fileAuthority: nil)
    }
}
