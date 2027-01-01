import Darwin
import MarkdownCore
@testable import WorkspaceKit
import XCTest

/// A repeated query in the same workspace generation must describe the files as they are now.
final class WorkspaceSearchRepeatedQueryTests: XCTestCase {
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

    /// The modification time alone does not show that a file changed.
    func testRepeatedQuerySeesAnEditWhoseModificationTimeWasRestored() async throws {
        let root = try makeRoot(["post.md": "needle one"])
        let service = WorkspaceSearchService()
        let request = try makeRequest(root: root, paths: ["post.md"])
        let before = await matchedPaths(service, request)
        XCTAssertEqual(before, ["post.md"])

        let descriptor = Darwin.open(root.appendingPathComponent("post.md").path, O_RDWR | O_CLOEXEC)
        defer { Darwin.close(descriptor) }
        var status = stat()
        XCTAssertEqual(Darwin.fstat(descriptor, &status), 0)
        XCTAssertEqual(Darwin.pwrite(descriptor, "nothing on", 10, 0), 10)
        var times = [status.st_atimespec, status.st_mtimespec]
        XCTAssertEqual(Darwin.futimens(descriptor, &times), 0)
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

    /// Ignore rules are part of the answer, so editing them must change a repeated search too.
    func testRepeatedQueryFollowsAnEditedIgnoreFile() async throws {
        let root = try makeRoot(["draft.md": "needle", "post.md": "needle", ".gitignore": "other.md\n"])
        let service = WorkspaceSearchService()
        let request = try makeRequest(root: root, paths: ["draft.md", "post.md"])
        let before = await matchedPaths(service, request)
        XCTAssertEqual(before, ["draft.md", "post.md"])

        let ignoreFile = root.appendingPathComponent(".gitignore")
        try Data("draft.md\n".utf8).write(to: ignoreFile)
        let afterEdit = await matchedPaths(service, request)
        XCTAssertEqual(afterEdit, ["post.md"])

        try FileManager.default.removeItem(at: ignoreFile)
        let afterRemoval = await matchedPaths(service, request)
        XCTAssertEqual(afterRemoval, ["draft.md", "post.md"])
    }

    // MARK: - Support

    private func makeRoot(_ files: [String: String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSearchRepeatedQueryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for (path, text) in files {
            try Data(text.utf8).write(to: url.appendingPathComponent(path))
        }
        return url
    }

    private func makeRequest(root: URL, paths: [String]) throws -> WorkspaceSearchRequest {
        try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: root),
            rootIdentity: "repeated-query-root",
            snapshot: WorkspaceFileSnapshot(entries: paths.map {
                .init(relativePath: $0, kind: .markdown, identity: $0, contentModificationDate: nil)
            }),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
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
