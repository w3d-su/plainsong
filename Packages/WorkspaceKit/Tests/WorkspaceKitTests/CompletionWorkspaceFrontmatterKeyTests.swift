import Foundation
@testable import WorkspaceKit
import XCTest

/// Sibling key scraping reads the leading block that `MarkdownFenceScanner.frontmatter(in:)`
/// reads, with the cases of MarkdownCore's `FrontmatterDetectorParityTests`.
final class CompletionWorkspaceFrontmatterKeyTests: XCTestCase {
    func testScrapesKeysOnlyFromTheBlockTheScannerReads() {
        let cases: [(source: String, keys: [String])] = [
            ("---\nkey: 1\nnested:\n  child: 2\n---\nbody: x", ["key", "nested", "child"]),
            ("---\r\nkey: 1\r\nnested:\r\n  child: 2\r\n---\r\nbody: x", ["key", "nested", "child"]),
            ("---\rkey: 1\rnested:\r  child: 2\r---\rbody: x", ["key", "nested", "child"]),
            ("--- \t\nkey: 1\n---\t \nbody: x", ["key"]),
            ("\u{FEFF}---\nkey: 1\n---\nbody: x", ["key"]),
            ("---\nkey: 1\n---", ["key"]),
            ("---\r\nkey: 1\r\n--- ", ["key"]),
            ("---\nkey: 1\n  ---\nmore: 2\n---\nbody: x", ["key", "more"]),
            ("---\n# note: 1\n\nkey: 1\n---\n", ["key"]),
            ("---\ngallery:\n  - caption: |\n      Note: hello\n    alt: x\n---\n", ["gallery", "alt"]),
            ("---\nnotes:\n  - |\n    Note: hello\n  - - >-\n      Also: this\ndraft: true\n---\n", ["notes", "draft"]),
            ("+++\nnote = \"a: b\"\n+++\nbody: x", []),
            ("  ---\nkey: 1\n---\nbody: x", []),
            ("\t---\nkey: 1\n---\nbody: x", []),
            ("\u{FEFF} ---\nkey: 1\n---\nbody: x", []),
            ("---\nkey: 1\n  ---\nbody: x", []),
            ("---\nkey: 1\nbody: x\n", []),
            ("---\nkey: 1\n...\nbody: x", []),
            ("----\nkey: 1\n----\nbody: x", []),
            ("---\nkey: 1\n--- x\nbody: x", []),
            ("---\nkey: 1\n+++\nbody: x", []),
            ("intro\n---\nkey: 1\n---\nbody: x", []),
        ]

        for testCase in cases {
            XCTAssertEqual(
                CompletionWorkspaceProvider.frontmatterKeys(in: testCase.source),
                testCase.keys,
                testCase.source.debugDescription
            )
        }
    }

    func testBoundedPrefixKeepsOnlyCompleteLines() {
        XCTAssertEqual(CompletionWorkspaceProvider.completeLines(of: "---\nkey: 1\n---"), "---\nkey: 1\n")
        XCTAssertEqual(CompletionWorkspaceProvider.completeLines(of: "---\nkey: 1\n---\nBo"), "---\nkey: 1\n---\n")
        XCTAssertEqual(
            CompletionWorkspaceProvider.completeLines(of: "---\r\nkey: 1\r\n---\r"),
            "---\r\nkey: 1\r\n---\r"
        )
        XCTAssertEqual(CompletionWorkspaceProvider.completeLines(of: "---\rkey: \u{6F22}\r"), "---\rkey: \u{6F22}\r")
        XCTAssertEqual(CompletionWorkspaceProvider.completeLines(of: "--- no terminator"), "")
    }

    /// The bounded read ends on the `---` of a `----` line. Read alone, that line would
    /// close the block; the prefix does not show whether it does.
    func testSiblingWhoseBlockDoesNotCloseInsideThePrefixOffersNoKeys() async throws {
        let root = try makeTemporaryDirectory()
        let currentFile = root.appendingPathComponent("current.md")
        try "Body".write(to: currentFile, atomically: true, encoding: .utf8)

        let limit = CompletionWorkspaceProvider.siblingFrontmatterPrefixByteLimit
        let header = "---\ntruncated_key: value\n"
        let padding = "#" + String(repeating: "x", count: limit - 3 - header.utf8.count - 2) + "\n"
        let sibling = header + padding + "----\nlater_key: value\n---\nBody\n"
        XCTAssertEqual(Array((header + padding).utf8).count, limit - 3)
        try sibling.write(to: root.appendingPathComponent("long.md"), atomically: true, encoding: .utf8)

        let completeSibling = "---\r\ncr_lf_key: value\r\n--- \r\nBody\r\n"
        try completeSibling.write(to: root.appendingPathComponent("short.md"), atomically: true, encoding: .utf8)
        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)

        let workspace = try CompletionWorkspaceProvider().workspace(
            rootAuthority: capture.rootAuthority,
            currentFileLocation: capture.rootAuthority.canonicalizedLocation(forFileURL: currentFile),
            currentText: "Body",
            snapshot: capture.snapshot
        )

        XCTAssertEqual(workspace.frontmatterKeys, ["cr_lf_key"])
    }

    /// A file exactly as long as the prefix limit is read whole, so a closing fence at EOF
    /// without a line ending still closes its block.
    func testSiblingOfExactlyThePrefixLimitKeepsItsClosingFence() async throws {
        let root = try makeTemporaryDirectory()
        let currentFile = root.appendingPathComponent("current.md")
        try "Body".write(to: currentFile, atomically: true, encoding: .utf8)

        let limit = CompletionWorkspaceProvider.siblingFrontmatterPrefixByteLimit
        let header = "---\nexact_key: value\n"
        let padding = "#" + String(repeating: "x", count: limit - header.utf8.count - 3 - 2) + "\n"
        let sibling = header + padding + "---"
        XCTAssertEqual(sibling.utf8.count, limit)
        try sibling.write(to: root.appendingPathComponent("exact.md"), atomically: true, encoding: .utf8)
        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)

        let workspace = try CompletionWorkspaceProvider().workspace(
            rootAuthority: capture.rootAuthority,
            currentFileLocation: capture.rootAuthority.canonicalizedLocation(forFileURL: currentFile),
            currentText: "Body",
            snapshot: capture.snapshot
        )

        XCTAssertEqual(workspace.frontmatterKeys, ["exact_key"])
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompletionWorkspaceFrontmatterKeyTests")
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }
}
