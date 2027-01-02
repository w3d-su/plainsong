import Darwin
import Foundation
import MarkdownCore
@testable import WorkspaceKit
import XCTest

/// Search skips `canonicalizedLocation` when `isCanonicalRegularFile` is true, so
/// a true answer has to mean that the skipped call returns the same path or, for a file that
/// cannot be opened, the `unreadable` that the read then reports.
final class WorkspaceSearchCanonicalPathTests: XCTestCase {
    func testOnlyTheStoredSpellingOfAFileIsCanonical() throws {
        let tree = try makeWholePathTree()
        let entries = try makeWholePathZoo(in: tree)
        let authority = try tree.authority()

        for entry in entries {
            let what = String(entry.path.prefix(60))
            let isCanonical = authority.isCanonicalRegularFile(relativePath: entry.path)
            XCTAssertEqual(isCanonical, entry.isCanonical, what)
            do {
                let location = try authority.canonicalizedLocation(relativePath: entry.path)
                XCTAssertEqual(Array(location.relativePath.utf8) == Array(entry.path.utf8), isCanonical, what)
            } catch {
                guard isCanonical else { continue }
                XCTAssertEqual(error as? WorkspaceAnchoredFileSystemError, .unreadable, what)
            }
        }
    }

    func testAliasesHaveAnotherCanonicalPath() throws {
        let tree = try makeWholePathTree()
        _ = try makeWholePathZoo(in: tree)
        let authority = try tree.authority()
        for (alias, target) in ["link-in.md": "plain.md", "linked/a/b/post.md": "nested/a/b/post.md"] {
            XCTAssertFalse(authority.isCanonicalRegularFile(relativePath: alias))
            XCTAssertEqual(try authority.canonicalizedLocation(relativePath: alias).relativePath, target)
        }
    }

    func testFailedAliasLookupDistinguishesDanglingLinksFromMissingPaths() throws {
        let tree = try makeWholePathTree()
        let root = try tree.authority()
        try WholePathTree.check(symlink("missing.md", tree.path("alias.md")), "alias")
        try WholePathTree.check(symlink("missing", tree.path("linked")), "linked")
        for path in ["alias.md", "linked/post.md", "missing.md"] {
            XCTAssertThrowsError(try root.canonicalizedLocation(relativePath: path, forSearch: true)) {
                XCTAssertEqual($0 as? WorkspaceAnchoredFileSystemError, path == "missing.md" ? .missing : .symbolicLink)
            }
        }
    }

    /// Two names of one file: each name is canonical by itself, whichever was used last.
    func testHardLinksKeepTheirOwnNames() throws {
        let tree = try makeWholePathTree()
        try tree.write("shared", to: "a/first.md")
        try tree.write("other", to: "b/other.md")
        let names = ["a/first.md", "b/second.md", "third.md"]
        for name in names.dropFirst() {
            try WholePathTree.check(link(tree.path(names[0]), tree.path(name)), name)
        }
        try WholePathTree.check(link(tree.path(names[0]), tree.parent + "/outside.md"), "outside.md")
        let authority = try tree.authority()

        for name in names + names.reversed() {
            _ = tree.current(names[0])
            _ = access(tree.parent + "/outside.md", F_OK)
            if authority.isCanonicalRegularFile(relativePath: name) {
                XCTAssertEqual(try authority.canonicalizedLocation(relativePath: name).relativePath, name)
            } else {
                XCTFail("\(name) is a stored name")
            }
        }
    }

    func testNothingIsCanonicalOnceTheRootIsReplaced() throws {
        let tree = try makeWholePathTree()
        try tree.write("original", to: "nested/post.md")
        let authority = try tree.authority()
        XCTAssertFalse(authority.hasCaseInsensitiveCanonicalRename())
        XCTAssertTrue(authority.isCanonicalRegularFile(relativePath: "nested/post.md"))
        XCTAssertNoThrow(try authority.validateCanonicalSpelling())

        let moved = tree.parent + "/moved"
        try WholePathTree.check(rename(tree.root, moved), "root")
        XCTAssertFalse(authority.isCanonicalRegularFile(relativePath: "nested/post.md"), "moved")
        try WholePathTree.check(symlink(moved, tree.root), "root")
        XCTAssertFalse(authority.isCanonicalRegularFile(relativePath: "nested/post.md"), "symlink")
        XCTAssertFalse(authority.hasCaseInsensitiveCanonicalRename(), "a link back to the retained root")
        try WholePathTree.check(unlink(tree.root), "root")
        try tree.write("impostor", to: "nested/post.md")
        XCTAssertFalse(authority.isCanonicalRegularFile(relativePath: "nested/post.md"), "another folder")
        XCTAssertFalse(authority.hasCaseInsensitiveCanonicalRename(), "another folder")

        try FileManager.default.removeItem(atPath: tree.root)
        try WholePathTree.check(rename(moved, tree.root), "root")
        XCTAssertTrue(authority.isCanonicalRegularFile(relativePath: "nested/post.md"), "restored")
    }

    /// The captured prefix is stale. Only search planning can use the newly proven prefix.
    func testOnlySearchPlanningCanUseTheNewCanonicalRootSpelling() throws {
        let tree = try makeWholePathTree()
        try tree.write("original", to: "nested/post.md")
        let authority = try tree.authority()
        try XCTSkipUnless(tree.renameRootCase(), "Requires a case-insensitive volume")

        XCTAssertTrue(authority.hasCaseInsensitiveCanonicalRename())
        XCTAssertNoThrow(try authority.validateCanonicalSpelling())
        XCTAssertTrue(authority.searchPlanningRoot().isCanonicalRegularFile(relativePath: "nested/post.md"))
        XCTAssertFalse(authority.isCanonicalRegularFile(relativePath: "nested/post.md"))
        XCTAssertThrowsError(try authority.canonicalizedLocation(relativePath: "nested/post.md")) {
            XCTAssertEqual($0 as? WorkspaceAnchoredFileSystemError, .namespaceChanged)
        }
    }

    /// A folder above the root that became a symlink to its old self leads to the same root, but
    /// not by the captured spelling.
    func testALinkAboveTheRootIsNotTheCapturedSpelling() throws {
        let tree = try makeWholePathTree()
        let parent = tree.parent + "/above"
        let inner = WholePathTree(parent: parent)
        try inner.write("original", to: "post.md")
        let authority = try inner.authority()
        let location = try authority.location(relativePath: "post.md")
        try WholePathTree.check(rename(parent, tree.parent + "/moved"), "above")
        try WholePathTree.check(symlink("moved", parent), "above")

        XCTAssertFalse(authority.isCanonicalRegularFile(relativePath: "post.md"))
        XCTAssertThrowsError(try authority.validateCanonicalSpelling())
        for operation in WholePathOperation.allCases {
            XCTAssertEqual(operation.old(location), .failure(.namespaceChanged))
            XCTAssertEqual(operation.new(location), .failure(.namespaceChanged))
        }
    }
}
