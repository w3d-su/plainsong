import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// `readWholePath` and `validateWholePath` must answer like the folder-by-folder walk they
/// replace in search: same bytes, same metadata, same error, except where a table here says so.
/// The fixtures need a temporary folder on APFS.
final class WorkspaceSearchWholePathReadTests: XCTestCase {
    func testEveryKindOfPathReadsLikeTheFolderWalk() throws {
        let tree = try makeWholePathTree()
        let entries = try makeWholePathZoo(in: tree)
        let authority = try tree.authority()

        for entry in entries {
            let location = try authority.location(relativePath: entry.path)
            for cap in [1 << 20, 5, 0] {
                for operation in WholePathOperation.allCases {
                    let what = "\(operation) \(entry.path.prefix(60)) cap \(cap)"
                    let new = operation.new(location, maximumByteCount: cap)
                    let old = operation.old(location, maximumByteCount: cap)
                    if let oldError = entry.oldError {
                        XCTAssertEqual(old, .failure(oldError), what)
                    } else {
                        XCTAssertEqual(new, old, what)
                    }
                    switch entry.expected {
                    case let .text(text):
                        XCTAssertEqual(new, operation.current(entry.path, in: tree, maximumByteCount: cap), what)
                        guard case let .success(data, metadata) = new else { return XCTFail("\(what): \(new)") }
                        XCTAssertEqual(data, operation == .read ? Data(text.utf8).prefix(cap) : Data(), what)
                        XCTAssertEqual(metadata.byteCount, Int64(text.utf8.count), what)
                    case let .error(error):
                        XCTAssertEqual(new, .failure(error), what)
                    }
                }
            }
        }
    }

    /// Several chunks, and a file longer than the cap by one byte.
    func testLargeFilesReadLikeTheFolderWalk() throws {
        let tree = try makeWholePathTree()
        let text = String(repeating: "0123456789 內容\n", count: 12000)
        try tree.write(text, to: "large.md")
        let location = try tree.authority().location(relativePath: "large.md")
        let size = text.utf8.count
        XCTAssertGreaterThan(size, 3 * 64 * 1024)

        for cap in [size + 1, size, size - 1, 64 * 1024] {
            let new = WholePathOperation.read.new(location, maximumByteCount: cap)
            XCTAssertEqual(new, WholePathOperation.read.old(location, maximumByteCount: cap))
            XCTAssertEqual(new, tree.current("large.md", maximumByteCount: cap))
        }
    }

    func testReplacedRootsFailLikeTheFolderWalk() throws {
        let leaves = ["nested/post.md", "nested/missing.md", "missing/post.md", "link.md", "pipe.md", "nested"]
        for change in RootChange.allCases {
            let tree = try makeWholePathTree()
            try tree.write("original", to: "nested/post.md")
            try WholePathTree.check(symlink("nested/post.md", tree.path("link.md")), "link.md")
            try WholePathTree.check(mkfifo(tree.path("pipe.md"), 0o644), "pipe.md")
            let authority = try tree.authority()
            guard try change.apply(to: tree) else { continue }

            for leaf in leaves {
                let location = try authority.location(relativePath: leaf)
                for operation in WholePathOperation.allCases {
                    let what = "\(operation) \(leaf) after \(change)"
                    let old = operation.old(location)
                    let new = operation.new(location)
                    XCTAssertEqual(old, .failure(.namespaceChanged), what)
                    if let known = Self.knownRootDifferences["\(change) \(leaf)"] {
                        XCTAssertEqual(new.error, known, what)
                        if known == nil { XCTAssertEqual(new, operation.current(leaf, in: tree), what) }
                    } else {
                        XCTAssertEqual(new, old, what)
                    }
                }
            }
            if change.losesTheCapturedFolder {
                XCTAssertThrowsError(try authority.validateCanonicalSpelling(), "\(change)") {
                    XCTAssertEqual($0 as? WorkspaceAnchoredFileSystemError, .namespaceChanged)
                }
            }
        }
    }

    /// What the new functions do where the walk says `namespaceChanged`; `nil` is a success.
    /// None of them returns bytes from outside the captured folder. Each row is exact, so a
    /// change in the source shows up; without a row, both must give the same error.
    private static let knownRootDifferences: [String: WorkspaceAnchoredFileSystemError?] = {
        var rows: [String: WorkspaceAnchoredFileSystemError?] = [:]
        // The open succeeds inside the captured folder, and the leaf's kind is reported before
        // the root's name is checked.
        for change in [RootChange.movedAway, .replacedByFolder, .replacedByLink] {
            rows["\(change) nested"] = .notRegularFile
            rows["\(change) pipe.md"] = .notRegularFile
        }
        // The root still is the captured folder; only the case of its name changed.
        rows.updateValue(nil, forKey: "\(RootChange.renamedCase) nested/post.md")
        rows["\(RootChange.renamedCase) nested/missing.md"] = .missing
        rows["\(RootChange.renamedCase) missing/post.md"] = .missing
        rows["\(RootChange.renamedCase) link.md"] = .symbolicLink
        rows["\(RootChange.renamedCase) pipe.md"] = .notRegularFile
        rows["\(RootChange.renamedCase) nested"] = .notRegularFile
        return rows
    }()

    func testAnUnsearchableRootFails() throws {
        try XCTSkipIf(geteuid() == 0, "Permissions do not bind root")
        let tree = try makeWholePathTree()
        try tree.write("original", to: "post.md")
        let location = try tree.authority().location(relativePath: "post.md")
        try setMode(0, of: tree.root)
        for operation in WholePathOperation.allCases {
            // The folder is still the captured one, so the new error names the permission.
            XCTAssertEqual(operation.old(location), .failure(.namespaceChanged))
            XCTAssertEqual(operation.new(location), .failure(.unreadable))
        }
    }

    func testACancelledTaskGetsNoBytes() async throws {
        let tree = try makeWholePathTree()
        try tree.write("original", to: "post.md")
        let location = try tree.authority().location(relativePath: "post.md")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return WholePathOperation.allCases.flatMap { [$0.new(location), $0.old(location)] }
        }
        let outcomes = await task.value
        XCTAssertEqual(outcomes, Array(repeating: .failure(.cancelled), count: 4))
    }

    func testEventsArriveInOrder() throws {
        let tree = try makeWholePathTree()
        try tree.write("original", to: "nested/post.md")
        let location = try tree.authority().location(relativePath: "nested/post.md")
        let opening: [WorkspaceAnchoredFileSystem.Event] = [.rootAnchored, .parentAnchored, .fileOpened]
        let expected: [WholePathOperation: [WorkspaceAnchoredFileSystem.Event]] = [
            .read: opening + [.readChunk(0, 8, 8), .bytesRead, .postflight, .namespaceValidated],
            .validate: opening + [.postflight, .namespaceValidated],
        ]
        for operation in WholePathOperation.allCases {
            let events = EventLog()
            _ = operation.new(location, maximumByteCount: 8, hooks: .init(eventHandler: { events.append($0) }))
            XCTAssertEqual(events.all, expected[operation], "\(operation)")
        }
    }
}

private enum RootChange: CaseIterable {
    case movedAway, deleted, replacedByFolder, replacedByLink, renamedCase

    var losesTheCapturedFolder: Bool {
        self != .renamedCase
    }

    /// Returns false when the volume cannot show this change.
    func apply(to tree: WholePathTree) throws -> Bool {
        let moved = tree.parent + "/moved"
        switch self {
        case .deleted:
            try FileManager.default.removeItem(atPath: tree.root)
        case .renamedCase:
            guard access(tree.parent + "/WORKSPACE", F_OK) == 0 else { return false }
            try WholePathTree.check(rename(tree.root, tree.parent + "/WORKSPACE"), "root")
        case .movedAway, .replacedByFolder, .replacedByLink:
            try WholePathTree.check(rename(tree.root, moved), "root")
            if self == .replacedByFolder { try tree.write("impostor", to: "nested/post.md") }
            if self == .replacedByLink { try WholePathTree.check(symlink(moved, tree.root), "root") }
        }
        return true
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [WorkspaceAnchoredFileSystem.Event] = []

    var all: [WorkspaceAnchoredFileSystem.Event] {
        lock.withLock { events }
    }

    func append(_ event: WorkspaceAnchoredFileSystem.Event) {
        lock.withLock { events.append(event) }
    }
}
