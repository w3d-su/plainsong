@testable import WorkspaceKit
import XCTest

final class WorkspaceDirectoryScannerTests: XCTestCase {
    func testBatchedSiblingsKeepTheirOwnParentsAndExactNames() async throws {
        let root = try makeTemporaryDirectory()
        var paths: [String] = []
        for parent in ["one", "two"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(parent),
                withIntermediateDirectories: false
            )
            for index in 0 ..< 70 {
                let path = "\(parent)/\u{301}note-\(index).md"
                try Data("body".utf8).write(to: root.appendingPathComponent(path))
                paths.append(path)
            }
        }
        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)
        let entries = Dictionary(uniqueKeysWithValues: capture.snapshot.entries.map { ($0.relativePath, $0) })
        XCTAssertEqual(entries.count, paths.count + 2)
        for path in paths {
            let expected = try WorkspaceNoFollowItemInspector
                .inspect(at: capture.rootAuthority.location(relativePath: path))
            XCTAssertEqual(entries[path]?.mutationExpectation, expected)
        }
    }

    func testSnapshotClassifiesWorkspaceEntries() async throws {
        let root = try makeTemporaryDirectory()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("content"),
            withIntermediateDirectories: true
        )
        try "# Post".write(to: root.appendingPathComponent("content/post.md"), atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent("hero.png"))
        try "{}".write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let snapshot = try await WorkspaceDirectoryScanner().snapshot(root: root)
        let kindsByPath = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.relativePath, $0.kind) })

        XCTAssertEqual(kindsByPath["content"], .directory)
        XCTAssertEqual(kindsByPath["content/post.md"], .markdown)
        XCTAssertEqual(kindsByPath["hero.png"], .image)
        XCTAssertEqual(kindsByPath["package.json"], .other)
        XCTAssertFalse(snapshot.entries.contains { $0.relativePath.hasPrefix("/") })
    }

    func testSnapshotCaptureCarriesNoFollowMutationExpectations() async throws {
        let root = try makeTemporaryDirectory()
        let file = root.appendingPathComponent("post.md")
        let target = root.appendingPathComponent("target.md")
        let link = root.appendingPathComponent("alias.md")
        try "Post".write(to: file, atomically: false, encoding: .utf8)
        try "Target".write(to: target, atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: link.path,
            withDestinationPath: target.lastPathComponent
        )

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)
        let entries = Dictionary(uniqueKeysWithValues: capture.snapshot.entries.map {
            ($0.relativePath, $0)
        })

        XCTAssertEqual(entries["post.md"]?.mutationExpectation?.kind, .regularFile)
        XCTAssertEqual(entries["alias.md"]?.mutationExpectation?.kind, .symbolicLink)
        XCTAssertNotEqual(
            entries["alias.md"]?.mutationExpectation?.identity,
            entries["target.md"]?.mutationExpectation?.identity
        )
        XCTAssertEqual(
            try WorkspaceNoFollowItemInspector.inspect(
                at: capture.rootAuthority.location(relativePath: "post.md")
            ),
            entries["post.md"]?.mutationExpectation
        )
    }

    func testOnlyFoldersThatAreSystemPackagesHideTheirContents() async throws {
        let root = try makeTemporaryDirectory()
        let paths = [
            "Assets.xcassets/Logo.imageset/logo.png", "Notes.framework/readme.md", "Scene.scnassets/a.md",
            "X.app/Contents/a.md", "Marked/a.md", "Plain/a.md",
        ]
        for path in paths {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("body".utf8).write(to: file)
        }
        // A folder without an extension is a package when its Finder bundle bit is set.
        var marked = root.appendingPathComponent("Marked", isDirectory: true)
        var values = URLResourceValues()
        values.isPackage = true
        try marked.setResourceValues(values)

        let entries = try await WorkspaceDirectoryScanner().snapshot(root: root).entries
        let files = entries.filter { $0.kind != .directory }.map(\.relativePath)
        XCTAssertEqual(Set(files), [
            "Assets.xcassets/Logo.imageset/logo.png", "Notes.framework/readme.md", "Scene.scnassets/a.md", "Plain/a.md",
        ])
    }

    func testCancellationPropagatesIntoEnumerationWorker() async throws {
        let root = try makeTemporaryDirectory()
        try "Body".write(
            to: root.appendingPathComponent("post.md"),
            atomically: true,
            encoding: .utf8
        )
        let gate = ScannerCancellationGate()
        let scanner = WorkspaceDirectoryScanner(entryVisitHook: { _ in
            gate.waitForRelease()
        })

        let task = Task {
            try await scanner.snapshot(root: root)
        }
        XCTAssertTrue(gate.waitUntilEntered())
        task.cancel()
        gate.release()

        do {
            _ = try await task.value
            XCTFail("Cancelled enumeration unexpectedly produced a snapshot")
        } catch is CancellationError {
            // Expected: the structured utility worker saw cancellation after its entry hook.
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceDirectoryScannerTests")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Semaphores explicitly serialize the test hook's cross-task handoff.
private final class ScannerCancellationGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func waitForRelease() {
        entered.signal()
        released.wait()
    }

    func waitUntilEntered() -> Bool {
        entered.wait(timeout: .now() + 1) == .success
    }

    func release() {
        released.signal()
    }
}
