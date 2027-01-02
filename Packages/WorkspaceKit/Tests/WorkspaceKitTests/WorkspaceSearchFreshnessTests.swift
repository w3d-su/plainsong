import Darwin
import MarkdownCore
import os
@testable import WorkspaceKit
import XCTest

/// Search keeps no text between queries. A repeated query in the same workspace generation
/// must describe the files as they are now.
final class WorkspaceSearchFreshnessTests: XCTestCase {
    func testRepeatedQuerySeesAnInPlaceEditOfTheSameLength() async throws {
        let root = try makeRoot(["post.md": "needle one"])
        let service = WorkspaceSearchService()
        let request = try makeRequest(root: root, paths: ["post.md"])
        let before = await matchedPaths(service, request)
        XCTAssertEqual(before, ["post.md"])

        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("post.md"))
        try handle.write(contentsOf: Data("nothing on".utf8))
        try handle.close()
        let after = await matchedPaths(service, request)
        XCTAssertEqual(after, [])
    }

    /// A mapped write that is not synced yet moves neither timestamp, so only a new read can see it.
    func testRepeatedQuerySeesAnUnsyncedMemoryMappedEdit() async throws {
        let root = try makeRoot(["post.md": "nothing on"])
        let service = WorkspaceSearchService()
        let request = try makeRequest(root: root, paths: ["post.md"])
        let before = await matchedPaths(service, request)
        XCTAssertEqual(before, [])

        let descriptor = Darwin.open(root.appendingPathComponent("post.md").path, O_RDWR | O_CLOEXEC)
        defer { Darwin.close(descriptor) }
        let mapping = try XCTUnwrap(mmap(nil, 10, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0))
        try XCTSkipIf(mapping == MAP_FAILED, "The volume refused a shared mapping")
        defer { munmap(mapping, 10) }
        mapping.copyMemory(from: Array("needle one".utf8), byteCount: 10)
        let after = await matchedPaths(service, request)
        XCTAssertEqual(after, ["post.md"])
    }

    func testRepeatedQuerySeesAnAtomicReplacementAndARemoval() async throws {
        let root = try makeRoot(["a.md": "nothing", "b.md": "needle"])
        let service = WorkspaceSearchService()
        let request = try makeRequest(root: root, paths: ["a.md", "b.md"])
        let before = await matchedPaths(service, request)
        XCTAssertEqual(before, ["b.md"])

        try Data("needle now".utf8).write(to: root.appendingPathComponent("a.md"), options: .atomic)
        try FileManager.default.removeItem(at: root.appendingPathComponent("b.md"))
        let after = await matchedPaths(service, request)
        XCTAssertEqual(after, ["a.md"])
    }

    func testBatchedQueriesStayFreshAcrossManyFiles() async throws {
        let paths = (100 ..< 200).map { "note-\($0).md" }
        let root = try makeRoot(Dictionary(uniqueKeysWithValues: paths.map { ($0, "needle") }))
        let service = WorkspaceSearchService()
        let request = try makeRequest(root: root, paths: paths)
        let before = await matchedPaths(service, request)
        XCTAssertEqual(before, paths)

        try Data("changed".utf8).write(to: root.appendingPathComponent("note-150.md"))
        let after = await matchedPaths(service, request)
        XCTAssertEqual(after, paths.filter { $0 != "note-150.md" })
    }

    /// The byte filter that spares decoding may only skip files in which the search itself finds nothing.
    func testASCIIQueriesFindFullWidthDigitsLigaturesAndLookAlikes() async throws {
        let root = try makeRoot([
            "a.md": "西元２０２４年", "b.md": "第①章", "c.md": "ﬁnal draft", "d.md": "100 \u{212A}", "e.md": "無關",
            "f.md": "二〇二六年", "g.md": "步驟 ❶", "h.md": "٢٠٢٤",
        ])
        let service = WorkspaceSearchService()
        let paths = ["a.md", "b.md", "c.md", "d.md", "e.md", "f.md", "g.md", "h.md"]
        let expected = [
            ("2024", "a.md"), ("1", "b.md"), ("final", "c.md"), ("K", "d.md"), ("0", "f.md"), ("1", "g.md"),
            ("2024", "h.md"),
        ]
        for (query, path) in expected {
            let found = try await matchedPaths(service, makeRequest(root: root, paths: paths, query: query))
            XCTAssertTrue(found.contains(path), "\(query): \(found)")
            XCTAssertFalse(found.contains("e.md"), query)
        }
    }

    /// With a digit in the query, Foundation passes over accents and special spaces. The byte filter once
    /// dropped these files, so only unsaved text was found.
    func testQueriesWithDigitsFindTextWithAccentsAndSpecialSpaces() async throws {
        let cases = [
            ("10 000", "10\u{A0}000 €"), ("10 000", "10\u{202F}000 €"), ("3.5 mm", "3.5\u{A0}mm"),
            ("5 aout", "Le 5 août 2026"), ("3eme", "la 3ème fois"), ("4. marz", "4. März 2026"),
            ("7' tall", "about 7’ tall é"), ("100200", "100\u{200B}200"),
        ]
        let paths = cases.indices.map { "\($0).md" }
        let root = try makeRoot(Dictionary(uniqueKeysWithValues: zip(paths, cases.map(\.1))))
        for (path, (query, text)) in zip(paths, cases) {
            let found = try await matchedPaths(
                WorkspaceSearchService(), makeRequest(root: root, paths: paths, query: query)
            )
            XCTAssertTrue(found.contains(path), "\(query) in \(text): \(found)")
        }
    }

    /// Opening a pipe for reading waits for a writer.
    func testANamedPipeIsSkippedWithoutWaiting() async throws {
        let root = try makeRoot(["a.md": "needle"])
        XCTAssertEqual(mkfifo(root.appendingPathComponent("pipe.md").path, 0o600), 0)
        let found = try await matchedPaths(
            WorkspaceSearchService(), makeRequest(root: root, paths: ["a.md", "pipe.md"])
        )
        XCTAssertEqual(found, ["a.md"])
    }

    func testFilesOfAFolderThatMovedAwayAreNotRead() async throws {
        let root = try makeRoot(["a.md": "needle", "b.md": "needle"])
        let request = try makeRequest(root: root, paths: ["a.md", "b.md"])
        let config = SearchRunConfig(
            request: request, reader: WorkspaceSearchDiskFileReader(), usesFastRead: true,
            prefilter: RawUTF8Prefilter(query: request.query), accountingOnly: .init(initialState: false),
            runInWorker: true, perFileLimit: 10, fileSizeLimit: 1000
        )
        let unsaved = try WorkspaceSearchOverlay(relativePath: "b.md", text: "needle, not saved")
        let batch = [
            (0, WorkspaceSearchCandidate(relativePath: "a.md", overlay: nil)),
            (1, WorkspaceSearchCandidate(relativePath: "b.md", overlay: unsaved)),
        ]
        func isSkipped(_ outcome: SearchOutcome) -> Bool {
            if case .skipped(_, .unreadable) = outcome.payload { true } else { false }
        }

        let before = try await config.readAndMatch(batch[...])
        XCTAssertEqual(before.map(isSkipped), [false, false])
        let moved = root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: root, to: moved)
        addTeardownBlock { try? FileManager.default.removeItem(at: moved) }
        let after = try await config.readAndMatch(batch[...])
        XCTAssertEqual(after.map(isSkipped), [true, true])
        XCTAssertEqual(after.map(\.index), [0, 1])
    }

    func testManyFilesStayInsideTheReadWindow() async throws {
        let paths = (100 ..< 400).map { "note-\($0).md" }
        let root = try makeRoot(Dictionary(uniqueKeysWithValues: paths.map { ($0, "needle") }))
        var request = try makeRequest(root: root, paths: paths)
        request = WorkspaceSearchRequest(
            rootAuthority: request.rootAuthority, rootIdentity: request.rootIdentity, snapshot: request.snapshot,
            workspaceGeneration: 1, queryGeneration: 1, query: request.query,
            limits: WorkspaceSearchLimits(maximumConcurrentReads: 2)
        )
        var found: [String] = [], summary: WorkspaceSearchSummary?
        for await event in WorkspaceSearchService().events(for: request) {
            if case let .fileResult(_, result) = event { found.append(result.relativePath) }
            if case let .completed(_, value) = event { summary = value }
        }
        XCTAssertEqual(found, paths)
        let reads = try XCTUnwrap(summary?.readInstrumentation)
        XCTAssertEqual(reads.diskReadCount, paths.count)
        XCTAssertLessThanOrEqual(reads.maximumOutstandingReadCount, 2)
    }

    func testTheByteFilterKnowsEveryCharacterThatMatchesASCII() {
        var missed: [String] = []
        for value in UInt32(0x80) ... 0x10FFFF {
            guard let scalar = Unicode.Scalar(value), !(0x3400 ... 0x9FFF).contains(value),
                  ![.unassigned, .privateUse].contains(scalar.properties.generalCategory),
                  !RawUTF8Prefilter.matchesASCII(value) else { continue }
            let text = String(scalar), source = text as NSString
            let folded = source.folding(options: .caseInsensitive, locale: nil)
            var needles = Set<String>()
            for form in [text.decomposedStringWithCompatibilityMapping, folded, text.lowercased()] {
                let ascii = String(String.UnicodeScalarView(form.unicodeScalars.filter(\.isASCII)))
                needles.insert(ascii)
                needles.formUnion(ascii.map(String.init))
            }
            if needles.contains(where: {
                !$0.isEmpty && source.range(of: $0, options: .caseInsensitive).location != NSNotFound
            }) { missed.append(String(value, radix: 16)) }
        }
        XCTAssertEqual(missed, [])
        XCTAssertEqual(charactersMatchingOneASCIICharacter().filter { !RawUTF8Prefilter.matchesASCII($0) }, [])
        for (text, special) in [("２", true), ("①", true), ("ß", true), ("𝟚", true), ("〇", true), ("，中文é", false)] {
            XCTAssertEqual(RawUTF8Prefilter.scanUTF8(Data(text.utf8)).hasLookAlike, special, text)
        }
    }

    /// Searches all of Unicode for every visible ASCII character, one non-ASCII character per line.
    private func charactersMatchingOneASCIICharacter() -> Set<UInt32> {
        let text = NSMutableString(string: "\n")
        var scalars: [Int: UInt32] = [:]
        for value in UInt32(0x80) ... 0x10FFFF {
            guard let scalar = Unicode.Scalar(value),
                  ![.unassigned, .privateUse].contains(scalar.properties.generalCategory) else { continue }
            scalars[text.length] = value
            text.append(String(scalar) + "\n")
        }
        var found = Set<UInt32>()
        for ascii in UInt8(0x20) ... 0x7E {
            var rest = NSRange(location: 0, length: text.length)
            while rest.length > 0 {
                let match = text.range(of: String(UnicodeScalar(ascii)), options: .caseInsensitive, range: rest)
                guard match.location != NSNotFound else { break }
                if let value = scalars[match.location] { found.insert(value) }
                rest = NSRange(location: match.location + 1, length: text.length - match.location - 1)
            }
        }
        XCTAssertGreaterThan(found.count, 1000)
        return found
    }

    private func makeRoot(_ files: [String: String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSearchFreshnessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for (path, text) in files {
            try Data(text.utf8).write(to: url.appendingPathComponent(path))
        }
        return url
    }

    private func makeRequest(root: URL, paths: [String], query: String = "needle") throws -> WorkspaceSearchRequest {
        try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            rootIdentity: "freshness-root",
            snapshot: WorkspaceFileSnapshot(entries: paths.map {
                .init(relativePath: $0, kind: .markdown, identity: $0, contentModificationDate: nil)
            }),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: query)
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
