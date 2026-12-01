import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

final class WorkspaceSingleFileAccessTests: XCTestCase {
    /// A single-file Powerbox grant permits the file, not enumeration of its parent.
    /// Search-only POSIX permissions reproduce that distinction without a panel or grant.
    func testStandaloneFileReadAndWriteDoNotRequireListingParentDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-single-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let fileURL = root.appendingPathComponent("post.md")
        try "# Original\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: root.path)

        let listingDescriptor = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        let listingError = errno
        if listingDescriptor >= 0 { Darwin.close(listingDescriptor) }
        XCTAssertEqual(listingDescriptor, -1, "The fixture must deny reading directory contents")
        XCTAssertEqual(listingError, EACCES)

        let location = try WorkspaceFileSystemLocation(fileURL: fileURL)
        let store = MarkdownFileStore()
        let loaded = try store.loadResult(at: location)
        XCTAssertEqual(loaded.file.text, "# Original\n")

        let outcome = try store.save(
            text: "# Saved\n",
            at: location,
            expecting: .existingContent(loaded.metadata.identity, sha256Digest: loaded.sha256Digest)
        )
        guard case let .committedAndDurable(result) = outcome else {
            return XCTFail("Search-only parent access must preserve durable writes: \(outcome)")
        }
        XCTAssertEqual(result.cleanupState, .none)
        XCTAssertEqual(try store.load(at: location).text, "# Saved\n")
    }

    /// `~/.Trash` refuses listing to sandboxed apps (and to apps without Full Disk Access)
    /// while still permitting lookup, so a Trash result can only be proven without `readdir`.
    /// The literal spelling must still be exact: an equivalent spelling is a different entry.
    func testExactInspectionDoesNotRequireListingParentDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-exact-unlisted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let composed = "caf\u{00E9}.md"
        let decomposed = "cafe\u{0301}.md"
        try makeLiteralEntries(["post.md", composed], symbolicLink: "link.md", in: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: root.path)

        let listingDescriptor = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        let listingError = errno
        if listingDescriptor >= 0 { Darwin.close(listingDescriptor) }
        XCTAssertEqual(listingDescriptor, -1, "The fixture must deny reading directory contents")
        XCTAssertEqual(listingError, EACCES)

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let post = try authority.location(relativePath: "post.md")
        XCTAssertEqual(
            try WorkspaceNoFollowItemInspector.inspectExact(at: post),
            try WorkspaceNoFollowItemInspector.inspect(at: post)
        )
        let link = try authority.location(relativePath: "link.md")
        let linkExpectation = try WorkspaceNoFollowItemInspector.inspectExact(at: link)
        XCTAssertEqual(linkExpectation, try WorkspaceNoFollowItemInspector.inspect(at: link))
        XCTAssertEqual(linkExpectation.kind, .symbolicLink)
        let composedLocation = try authority.location(relativePath: composed)
        XCTAssertEqual(
            try WorkspaceNoFollowItemInspector.inspectExact(at: composedLocation),
            try WorkspaceNoFollowItemInspector.inspect(at: composedLocation)
        )

        var equivalents = [decomposed, "absent.md"]
        if try !WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: post) {
            equivalents.append("Post.md")
        }
        for leaf in equivalents {
            let location = try authority.location(relativePath: leaf)
            XCTAssertThrowsError(try WorkspaceNoFollowItemInspector.inspectExact(at: location)) {
                guard case WorkspaceAnchoredFileSystemError.missing = $0 else {
                    return XCTFail("\(Array(leaf.utf8)) must not match a stored spelling: \($0)")
                }
            }
        }
    }

    /// Darwin keeps these exact bytes; Foundation would decompose a precomposed name.
    private func makeLiteralEntries(
        _ leaves: [String],
        symbolicLink linkLeaf: String,
        in root: URL
    ) throws {
        for leaf in leaves {
            let descriptor = (root.path + "/" + leaf).withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
            }
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            Darwin.close(descriptor)
        }
        let linked = try XCTUnwrap(leaves.first)
        XCTAssertEqual(Darwin.symlink(linked, root.path + "/" + linkLeaf), 0)
    }
}
