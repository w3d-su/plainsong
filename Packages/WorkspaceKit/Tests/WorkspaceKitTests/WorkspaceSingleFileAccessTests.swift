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

        assertRefusesListing(root)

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
        let composed = "caf\u{00E9}.md"
        // NAME_MAX three-byte characters: 765 UTF-8 bytes, the longest name APFS stores.
        let longest = String(repeating: "\u{6F22}", count: Int(NAME_MAX))
        XCTAssertEqual(longest.utf8.count, 765)
        let root = try makeUnlistableDirectory(
            "plainsong-exact-unlisted",
            files: ["post.md", composed, longest],
            directory: "drafts",
            symbolicLink: "link.md"
        )
        defer { removeTemporaryDirectory(root) }

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        for leaf in ["post.md", composed, longest, "drafts"] {
            let location = try authority.location(relativePath: leaf)
            XCTAssertEqual(
                try WorkspaceNoFollowItemInspector.inspectExact(at: location),
                try WorkspaceNoFollowItemInspector.inspect(at: location)
            )
        }
        let drafts = try authority.location(relativePath: "drafts")
        XCTAssertEqual(try WorkspaceNoFollowItemInspector.inspectExact(at: drafts).kind, .directory)
        let link = try authority.location(relativePath: "link.md")
        let linkExpectation = try WorkspaceNoFollowItemInspector.inspectExact(at: link)
        XCTAssertEqual(linkExpectation, try WorkspaceNoFollowItemInspector.inspect(at: link))
        XCTAssertEqual(linkExpectation.kind, .symbolicLink)

        let post = try authority.location(relativePath: "post.md")
        var equivalents = ["cafe\u{0301}.md", "absent.md"]
        if try !WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: post) {
            equivalents.append("Post.md")
        }
        for leaf in equivalents {
            try assertMissingExactEntry(at: authority.location(relativePath: leaf))
        }
    }

    /// An equivalent spelling looked up before the literal one reaches the entry, and the stored
    /// name still refuses it: a mismatch, not a missing entry, and the lookup does not change
    /// the name the literal spelling then finds.
    func testUnlistedEquivalentSpellingLookedUpFirstIsNotLiteral() throws {
        let composed = "na\u{00EF}ve.md"
        let root = try makeUnlistableDirectory(
            "plainsong-exact-variant-first",
            files: ["Fresh.md", composed]
        )
        defer { removeTemporaryDirectory(root) }

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        var variants = [(literal: composed, variant: "nai\u{0308}ve.md")]
        let fresh = try authority.location(relativePath: "Fresh.md")
        if try !WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: fresh) {
            variants.append((literal: "Fresh.md", variant: "fresh.md"))
        }
        for (literal, variant) in variants {
            let variantLocation = try authority.location(relativePath: variant)
            let reached = try WorkspaceNoFollowItemInspector.inspect(at: variantLocation)
            assertMissingExactEntry(at: variantLocation)
            XCTAssertEqual(
                try WorkspaceNoFollowItemInspector.inspectExact(
                    at: authority.location(relativePath: literal)
                ),
                reached
            )
        }
    }

    /// `getattrlistat` resolves every `/` in the name and a leading one discards the parent,
    /// so the stored-name lookup takes one component only, as `fstatat` and `openat` do here.
    /// `.` and `..` are never a literal entry, as in a listing.
    func testUnlistedExactLookupStaysInsideItsParent() throws {
        let child = try makeUnlistableDirectory(
            "plainsong-stored-name",
            files: ["post.md"],
            directory: "drafts"
        )
        defer { removeTemporaryDirectory(child) }
        let parent = child.path.withCString {
            Darwin.open($0, O_SEARCH | O_DIRECTORY | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(parent, 0)
        defer { Darwin.close(parent) }

        XCTAssertEqual(
            try WorkspaceAnchoredFileSystem.storedEntryName(parentDescriptor: parent, leaf: "post.md"),
            Array("post.md".utf8)
        )
        let multiComponentLeaves = [
            "drafts/../post.md",
            "../" + child.lastPathComponent + "/post.md",
            child.path + "/post.md",
            "",
        ]
        for leaf in multiComponentLeaves {
            XCTAssertThrowsError(
                try WorkspaceAnchoredFileSystem.storedEntryName(parentDescriptor: parent, leaf: leaf)
            ) {
                guard case WorkspaceAnchoredFileSystemError.namespaceChanged = $0 else {
                    return XCTFail("\(leaf) must be refused before the lookup: \($0)")
                }
            }
        }
        for leaf in [".", ".."] {
            XCTAssertNil(
                try WorkspaceAnchoredFileSystem.exactDirectoryEntry(parentDescriptor: parent, leaf: leaf)
            )
        }
    }

    func testHardLinkedFileIsNamedWithoutListingItsParentDirectory() throws {
        let root = try makeUnlistableDirectory("plainsong-hard-link", files: ["a.md"])
        defer { removeTemporaryDirectory(root) }
        XCTAssertEqual(Darwin.link(root.path + "/a.md", root.path + "/b.md"), 0)

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        XCTAssertEqual(try authority.canonicalizedLocation(relativePath: "a.md").relativePath, "a.md")
    }

    /// A search-only (`0o300`) directory holding the literal entries, as `~/.Trash` is to a
    /// sandboxed app: lookup works, listing is refused.
    private func makeUnlistableDirectory(
        _ prefix: String,
        files: [String],
        directory: String? = nil,
        symbolicLink: String? = nil
    ) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try makeLiteralEntries(files, directory: directory, symbolicLink: symbolicLink, in: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: root.path)
        assertRefusesListing(root)
        return root
    }

    private func removeTemporaryDirectory(_ directory: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Search-only permission: the directory permits lookup and refuses reading its entries.
    private func assertRefusesListing(
        _ directory: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let (descriptor, openError) = directory.path.withCString { path -> (Int32, Int32) in
            let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            return (descriptor, errno)
        }
        if descriptor >= 0 { Darwin.close(descriptor) }
        XCTAssertEqual(
            descriptor,
            -1,
            "The fixture must deny reading directory contents",
            file: file,
            line: line
        )
        XCTAssertEqual(openError, EACCES, file: file, line: line)
    }

    private func assertMissingExactEntry(
        at location: WorkspaceFileSystemLocation,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try WorkspaceNoFollowItemInspector.inspectExact(at: location),
            file: file,
            line: line
        ) {
            guard case WorkspaceAnchoredFileSystemError.missing = $0 else {
                let bytes = Array(location.relativePath.utf8)
                return XCTFail("\(bytes) must not match a stored spelling: \($0)", file: file, line: line)
            }
        }
    }

    /// Darwin keeps these exact bytes; Foundation would decompose a precomposed name.
    private func makeLiteralEntries(
        _ leaves: [String],
        directory: String?,
        symbolicLink linkLeaf: String?,
        in root: URL
    ) throws {
        for leaf in leaves {
            let descriptor = (root.path + "/" + leaf).withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
            }
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            Darwin.close(descriptor)
        }
        if let directory {
            XCTAssertEqual(Darwin.mkdir(root.path + "/" + directory, 0o700), 0)
        }
        if let linkLeaf {
            let linked = try XCTUnwrap(leaves.first)
            XCTAssertEqual(Darwin.symlink(linked, root.path + "/" + linkLeaf), 0)
        }
    }
}
