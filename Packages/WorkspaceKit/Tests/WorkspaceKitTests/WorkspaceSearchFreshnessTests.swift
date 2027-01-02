import Darwin
import Foundation
import MarkdownCore
@testable import WorkspaceKit
import XCTest

/// The production search, without an event handler: each search describes the files as they are
/// now, whatever the snapshot or an earlier search said.
final class WorkspaceSearchFreshnessTests: XCTestCase {
    func testTheNextSearchSeesEditsReplacementsDeletionsAndRenames() async throws {
        let tree = try makeWholePathTree()
        for name in ["deleted.md", "edited.md", "renamed.md", "replaced.md"] {
            try tree.write("needle 1", to: "posts/" + name)
        }
        try tree.write("nothing", to: "posts/filled.md")
        let paths = ["deleted", "edited", "filled", "new-name", "renamed", "replaced"].map { "posts/\($0).md" }
        let request = try makeRequest(tree, paths: paths)
        let before = await search(request)
        XCTAssertEqual(before.found, ["posts/deleted.md", "posts/edited.md", "posts/renamed.md", "posts/replaced.md"])
        XCTAssertEqual(before.skipped, [.init(relativePath: "posts/new-name.md", reason: .disappeared)])

        try tree.overwrite("posts/edited.md", with: "nothing!")
        try WholePathTree.check(unlink(tree.path("posts/deleted.md")), "deleted.md")
        try WholePathTree.check(rename(tree.path("posts/renamed.md"), tree.path("posts/new-name.md")), "renamed.md")
        for (name, text) in ["replaced.md": "nothing!", "filled.md": "needle 2"] {
            try tree.write(text, to: "posts/temporary")
            try WholePathTree.check(rename(tree.path("posts/temporary"), tree.path("posts/" + name)), name)
        }

        let after = await search(request)
        XCTAssertEqual(after.found, ["posts/filled.md", "posts/new-name.md"])
        XCTAssertEqual(after.skipped, [
            .init(relativePath: "posts/deleted.md", reason: .disappeared),
            .init(relativePath: "posts/renamed.md", reason: .disappeared),
        ])
    }

    /// Enough files for the planner to work in parallel batches.
    func testManyFilesStayFreshAcrossBatches() async throws {
        let tree = try makeWholePathTree()
        let paths = (100 ..< 300).map { "folder-\($0 % 7)/note-\($0).md" }.sorted()
        for path in paths {
            try tree.write("needle", to: path)
        }
        let request = try makeRequest(tree, paths: paths)
        let before = await search(request)
        XCTAssertEqual(before.found, paths)

        let edited = paths[10], removed = paths[150]
        try tree.overwrite(edited, with: "changed")
        try WholePathTree.check(unlink(tree.path(removed)), removed)
        let after = await search(request)
        XCTAssertEqual(after.found, paths.filter { $0 != edited && $0 != removed })
        XCTAssertEqual(after.skipped, [.init(relativePath: removed, reason: .disappeared)])
    }

    func testAFileOrFolderThatBecameAnOutsideLinkIsAnEscape() async throws {
        let tree = try makeWholePathTree()
        for path in ["file.md", "folder/post.md", "kept.md"] {
            try tree.write("needle", to: path)
        }
        try WholePathTree.write("needle outside", toAbsolutePath: tree.parent + "/outside/post.md")
        let request = try makeRequest(tree, paths: ["file.md", "folder/post.md", "kept.md"])
        let before = await search(request)
        XCTAssertEqual(before.found, ["file.md", "folder/post.md", "kept.md"])

        try WholePathTree.check(unlink(tree.path("file.md")), "file.md")
        try WholePathTree.check(symlink("../outside/post.md", tree.path("file.md")), "file.md")
        try FileManager.default.removeItem(atPath: tree.path("folder"))
        try WholePathTree.check(symlink("../outside", tree.path("folder")), "folder")
        let after = await search(request)
        XCTAssertEqual(after.found, ["kept.md"])
        XCTAssertEqual(after.skipped, [
            .init(relativePath: "file.md", reason: .symlinkEscape),
            .init(relativePath: "folder/post.md", reason: .symlinkEscape),
        ])
    }

    /// Aliases sort before and after their target, so the order cannot decide the outcome.
    func testAliasesAndTheirTargetAreOneCandidate() async throws {
        let tree = try makeWholePathTree()
        try tree.write("needle", to: "folder/target.md")
        for alias in ["alias.md", "z-alias.md"] {
            try WholePathTree.check(symlink("folder/target.md", tree.path(alias)), alias)
        }
        try WholePathTree.check(symlink("folder", tree.path("linked")), "linked")
        var paths = ["alias.md", "folder/target.md", "linked/target.md", "z-alias.md"]
        if tree.ignoresCase(of: "folder/target.md") { paths.append("folder/TARGET.md") }

        let outcome = try await search(makeRequest(tree, paths: paths))
        XCTAssertEqual(outcome.found, ["folder/target.md"])
        XCTAssertEqual(outcome.skipped, [])
        XCTAssertEqual(outcome.summary?.candidateFileCount, 1)
        XCTAssertEqual(outcome.summary?.searchedFileCount, 1)
    }

    func testAReplacedRootGivesNoResults() async throws {
        let paths = ["nested/post.md", "post.md"]
        for replacement in ["nothing", "folder", "link"] {
            let tree = try makeWholePathTree()
            for path in paths {
                try tree.write("needle", to: path)
            }
            let request = try makeRequest(tree, paths: paths)
            let before = await search(request)
            XCTAssertEqual(before.found, paths, replacement)

            try WholePathTree.check(rename(tree.root, tree.parent + "/moved"), "root")
            if replacement == "folder" { try paths.forEach { try tree.write("needle in another folder", to: $0) } }
            if replacement == "link" { try WholePathTree.check(symlink("moved", tree.root), "root") }
            let after = await search(request)
            XCTAssertEqual(after.found, [], replacement)
            XCTAssertEqual(
                after.skipped, paths.map { .init(relativePath: $0, reason: .symlinkEscape) }, replacement
            )
        }
    }

    /// The root is still the captured folder, so a search that starts after the rename finds the
    /// files by their snapshot paths. Symlinks cannot be resolved then, so no file is read through one.
    func testASearchAfterACaseOnlyRootRenameStillFindsTheFiles() async throws {
        let tree = try makeWholePathTree()
        for path in ["deleted.md", "nested/post.md", "post.md"] {
            try tree.write("needle", to: path)
        }
        try WholePathTree.write("needle outside", toAbsolutePath: tree.parent + "/outside.md")
        for (link, target) in ["link-in.md": "post.md", "link-out.md": "../outside.md"] {
            try WholePathTree.check(symlink(target, tree.path(link)), link)
        }
        let request = try makeRequest(
            tree, paths: ["deleted.md", "link-in.md", "link-out.md", "nested/post.md", "post.md"]
        )
        let before = await search(request)
        XCTAssertEqual(before.found, ["deleted.md", "nested/post.md", "post.md"])
        XCTAssertEqual(before.skipped, [.init(relativePath: "link-out.md", reason: .symlinkEscape)])

        try WholePathTree.check(unlink(tree.path("deleted.md")), "deleted.md")
        try XCTSkipUnless(tree.renameRootCase(), "Requires a case-insensitive volume")
        let after = await search(request)
        XCTAssertEqual(after.found, ["nested/post.md", "post.md"])
        XCTAssertEqual(after.skipped, [
            .init(relativePath: "deleted.md", reason: .disappeared),
            .init(relativePath: "link-in.md", reason: .symlinkEscape),
            .init(relativePath: "link-out.md", reason: .symlinkEscape),
        ])
    }

    func testAnUnreadableFileIsReportedOnceAndTheSearchCompletes() async throws {
        try XCTSkipIf(geteuid() == 0, "Permissions do not bind root")
        let tree = try makeWholePathTree()
        for path in ["closed.md", "folder/post.md", "open.md"] {
            try tree.write("needle", to: path)
        }
        try setMode(0, of: tree.path("closed.md"))
        try setMode(0, of: tree.path("folder"))

        let outcome = try await search(makeRequest(tree, paths: ["closed.md", "folder/post.md", "open.md"]))
        XCTAssertEqual(outcome.found, ["open.md"])
        XCTAssertEqual(outcome.skipped, [
            .init(relativePath: "closed.md", reason: .unreadable),
            .init(relativePath: "folder/post.md", reason: .unreadable),
        ])
        XCTAssertEqual(outcome.summary?.candidateFileCount, 3)
        XCTAssertEqual(outcome.summary?.skippedFileCount, 2)
    }

    /// The planner no longer opens a file to plan it, so an ignore rule decides before anything
    /// finds out that the file is unreadable. Until then such a file was reported as unreadable.
    func testAnIgnoreRuleWinsOverAnUnreadableFile() async throws {
        try XCTSkipIf(geteuid() == 0, "Permissions do not bind root")
        let tree = try makeWholePathTree()
        for path in ["closed.md", "open.md"] {
            try tree.write("needle", to: path)
        }
        try tree.write("closed.md\n", to: ".gitignore")
        try setMode(0, of: tree.path("closed.md"))

        let outcome = try await search(makeRequest(tree, paths: ["closed.md", "open.md"]))
        XCTAssertEqual(outcome.found, ["open.md"])
        XCTAssertEqual(outcome.skipped, [])
        XCTAssertEqual(outcome.summary?.ignoredFileCount, 1)
        XCTAssertEqual(outcome.summary?.skippedFileCount, 0)
    }

    private struct Outcome {
        var found: [String] = []
        var skipped: [WorkspaceSearchSkippedFile] = []
        var summary: WorkspaceSearchSummary?
    }

    private func search(_ request: WorkspaceSearchRequest) async -> Outcome {
        var outcome = Outcome()
        for await event in WorkspaceSearchService().events(for: request) {
            switch event {
            case let .fileResult(_, result): outcome.found.append(result.relativePath)
            case let .skippedFile(_, file): outcome.skipped.append(file)
            case let .completed(_, summary): outcome.summary = summary
            default: break
            }
        }
        XCTAssertNotNil(outcome.summary, "The search did not finish")
        return outcome
    }

    private func makeRequest(_ tree: WholePathTree, paths: [String]) throws -> WorkspaceSearchRequest {
        try WorkspaceSearchRequest(
            rootAuthority: tree.authority(),
            snapshot: WorkspaceFileSnapshot(entries: paths.map {
                .init(relativePath: $0, kind: .markdown, identity: $0, contentModificationDate: nil)
            }),
            workspaceGeneration: 1,
            queryGeneration: 1,
            query: TextSearchQuery(pattern: "needle")
        )
    }
}
