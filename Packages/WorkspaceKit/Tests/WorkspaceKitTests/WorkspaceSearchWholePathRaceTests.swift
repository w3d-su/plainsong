import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// Changes the tree while `readWholePath` or `validateWholePath` runs.
///
/// A success must describe what the path names after the change, opened again from the root's
/// name without any link. Everything else must be an error, and the walk's error unless
/// `knownDifferences` says otherwise.
final class WorkspaceSearchWholePathRaceTests: XCTestCase {
    func testAChangeAtAnyStepIsNeverReadAsTheOldTree() throws {
        for operation in WholePathOperation.allCases {
            for moment in Moment.allCases where operation == .read || moment != .bytesRead {
                for change in Change.allCases {
                    let key = "\(operation) \(moment) \(change)"
                    let old = try run(operation.old, change: change, at: moment, checkingSuccessWith: nil)
                    let new = try run(operation.new, change: change, at: moment, checkingSuccessWith: operation)
                    if let known = Self.knownDifferences[key] {
                        XCTAssertEqual(old, known.old, key)
                        XCTAssertEqual(new, known.new, key)
                    } else {
                        XCTAssertEqual(new, old, key)
                    }
                    if moment == .bytesRead || moment == .postflight {
                        XCTAssertEqual(new, change.newErrorAfterTheOpen(for: operation), key)
                    }
                }
            }
        }
    }

    func testFailedOpenDoesNotProbeThroughANewIntermediateLink() throws {
        for operation in WholePathOperation.allCases {
            let tree = try makeWholePathTree()
            let folder = tree.path("nested")
            let outside = tree.parent + "/outside"
            try WholePathTree.makeFolder(folder)
            try WholePathTree.makeFolder(outside)
            // A diagnostic fstatat with only AT_SYMLINK_NOFOLLOW would see this outside
            // symlink and change the original ENOENT into a symbolic-link error.
            try WholePathTree.check(symlink("unused", outside + "/post.md"), "outside leaf")
            let location = try tree.authority().location(relativePath: "nested/post.md")
            let substitution = OneShot {
                try WholePathTree.check(rename(folder, tree.path("moved")), "move folder")
                try WholePathTree.check(symlink(outside, folder), "substitute link")
            }
            var hooks = WorkspaceAnchoredFileSystem.Hooks()
            hooks.afterWholePathOpenFailure = {
                substitution.run()
                errno = EACCES
            }

            let result = operation.new(location, hooks: hooks)
            try substitution.verify()
            XCTAssertEqual(result, .failure(.missing), "\(operation)")
            XCTAssertEqual(operation.new(location), .failure(.symbolicLink), "\(operation)")
        }
    }

    /// `nil` stands for a success; the new function's success must match the disk.
    fileprivate typealias Outcome = WorkspaceAnchoredFileSystemError?

    /// Exact outcomes where the two differ. Delete a row to demand the same outcome again.
    private static let knownDifferences: [String: (old: Outcome, new: Outcome)] = {
        var rows: [String: (old: Outcome, new: Outcome)] = [:]
        for operation in WholePathOperation.allCases {
            // The walk already held the folder open. One open finds what the path names now.
            rows["\(operation) parentAnchored moveFolder"] = (.namespaceChanged, .missing)
            rows["\(operation) parentAnchored linkFolder"] = (.namespaceChanged, .symbolicLink)
            for moment in Moment.allCases {
                // The path still names the same unchanged file, through another folder.
                if moment != .rootAnchored {
                    rows["\(operation) \(moment) swapFolderForHardLinkTwin"] = (.namespaceChanged, nil)
                }
                // The walk reopens the root with a trailing slash, which follows a final link.
                rows["\(operation) \(moment) linkRoot"] = (nil, .namespaceChanged)
            }
        }
        return rows
    }()

    private func run(
        _ implementation: (WorkspaceFileSystemLocation, Int, WorkspaceAnchoredFileSystem.Hooks) -> WholePathOutcome,
        change: Change,
        at moment: Moment,
        checkingSuccessWith operation: WholePathOperation?
    ) throws -> Outcome {
        let tree = try makeWholePathTree()
        try tree.write(Change.original, to: Change.leaf)
        try WholePathTree.makeFolder(tree.path("twin"))
        try WholePathTree.check(link(tree.path(Change.leaf), tree.path("twin/post.md")), "twin")
        let location = try tree.authority().location(relativePath: Change.leaf)

        let action = OneShot { try change.apply(to: tree) }
        let outcome = implementation(location, 1 << 20, .init(eventHandler: { event in
            if event == moment.event { action.run() }
        }))
        try action.verify()

        switch outcome {
        case .success:
            if let operation {
                XCTAssertEqual(outcome, operation.current(Change.leaf, in: tree), "\(operation) \(moment) \(change)")
            }
            return nil
        case let .failure(error):
            return error
        case let .unexpectedError(text):
            XCTFail("\(moment) \(change): \(text)")
            return nil
        }
    }
}

private enum Moment: CaseIterable {
    case rootAnchored, parentAnchored, fileOpened, bytesRead, postflight

    var event: WorkspaceAnchoredFileSystem.Event {
        switch self {
        case .rootAnchored: .rootAnchored
        case .parentAnchored: .parentAnchored
        case .fileOpened: .fileOpened
        case .bytesRead: .bytesRead
        case .postflight: .postflight
        }
    }
}

private enum Change: CaseIterable {
    case replaceLeaf, removeLeaf, linkLeaf, append, rewriteKeepingTime
    case moveFolder, linkFolder, swapFolderForHardLinkTwin
    case moveRoot, replaceRoot, linkRoot

    static let leaf = "nested/post.md"
    static let original = "original text"
    static let rewritten = "rewritten txt"

    /// The error once the bytes are read, or `nil` where the path still names that same file.
    /// A validation returns no bytes, so new content does not matter to it.
    func newErrorAfterTheOpen(for operation: WholePathOperation) -> WorkspaceAnchoredFileSystemError? {
        switch self {
        case .append, .rewriteKeepingTime: operation == .read ? .unstable : nil
        case .swapFolderForHardLinkTwin: nil
        default: .namespaceChanged
        }
    }

    func apply(to tree: WholePathTree) throws {
        let leaf = tree.path(Self.leaf), folder = tree.path("nested"), moved = tree.parent + "/moved"
        switch self {
        case .replaceLeaf:
            try WholePathTree.write(Self.rewritten, toAbsolutePath: moved)
            try WholePathTree.check(rename(moved, leaf), "leaf")
        case .removeLeaf:
            try WholePathTree.check(unlink(leaf), "leaf")
        case .linkLeaf:
            try WholePathTree.check(rename(leaf, moved), "leaf")
            try WholePathTree.check(symlink(moved, leaf), "leaf")
        case .append:
            let descriptor = open(leaf, O_WRONLY | O_APPEND | O_CLOEXEC)
            try WholePathTree.check(descriptor, "leaf")
            defer { close(descriptor) }
            try WholePathTree.writeBytes(" and more", to: descriptor)
        case .rewriteKeepingTime:
            try rewriteKeepingTime(leaf)
        case .moveFolder:
            try WholePathTree.check(rename(folder, moved), "folder")
        case .linkFolder:
            try WholePathTree.check(rename(folder, moved), "folder")
            try WholePathTree.check(symlink(moved, folder), "folder")
        case .swapFolderForHardLinkTwin:
            try WholePathTree.check(rename(folder, moved), "folder")
            try WholePathTree.check(rename(tree.path("twin"), folder), "folder")
        case .moveRoot, .replaceRoot, .linkRoot:
            try changeRoot(of: tree, movingItTo: moved)
        }
    }

    private func changeRoot(of tree: WholePathTree, movingItTo moved: String) throws {
        try WholePathTree.check(rename(tree.root, moved), "root")
        if self == .replaceRoot { try tree.write(Self.rewritten, to: Self.leaf) }
        if self == .linkRoot { try WholePathTree.check(symlink(moved, tree.root), "root") }
    }

    /// Same length, same modification time: only the change time tells.
    private func rewriteKeepingTime(_ leaf: String) throws {
        let descriptor = open(leaf, O_WRONLY | O_CLOEXEC)
        try WholePathTree.check(descriptor, "leaf")
        defer { close(descriptor) }
        var before = stat(), after = stat()
        try WholePathTree.check(fstat(descriptor, &before), "leaf")
        try WholePathTree.writeBytes(Self.rewritten, to: descriptor)
        try WholePathTree.check(futimens(descriptor, [before.st_atimespec, before.st_mtimespec]), "leaf")
        try WholePathTree.check(fstat(descriptor, &after), "leaf")
        let first = WorkspaceCoherentFileReader.metadata(from: before)
        let second = WorkspaceCoherentFileReader.metadata(from: after)
        guard first.byteCount == second.byteCount, first.modificationSeconds == second.modificationSeconds,
              first.modificationNanoseconds == second.modificationNanoseconds, first != second
        else { throw POSIXError(.EINVAL) }
    }
}

private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private let operation: () throws -> Void
    private var result: Result<Void, Error>?

    init(_ operation: @escaping () throws -> Void) {
        self.operation = operation
    }

    func run() {
        lock.withLock {
            guard result == nil else { return }
            result = Result { try operation() }
        }
    }

    /// Fails when the change threw or its moment never came.
    func verify() throws {
        try lock.withLock { try XCTUnwrap(result, "The moment never came").get() }
    }
}
