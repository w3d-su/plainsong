import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// Names, links and attributes that a workspace has to keep exactly as they are on disk.
final class WorkspaceFileRuleTests: XCTestCase {
    func testScannerListsNoHiddenFileOrFolder() async throws {
        let root = try makeTemporaryDirectory()
        let folder = root.appendingPathComponent(".astro", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "# Hidden".write(to: folder.appendingPathComponent("types.md"), atomically: true, encoding: .utf8)
        try "# Hidden".write(to: root.appendingPathComponent(".draft.md"), atomically: true, encoding: .utf8)
        try "# Visible".write(to: root.appendingPathComponent("index.md"), atomically: true, encoding: .utf8)

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)

        XCTAssertEqual(capture.snapshot.entries.map(\.relativePath), ["index.md"])
    }

    func testScannerKeepsAByteOrderMarkThatStartsAName() async throws {
        let root = try makeTemporaryDirectory()
        let folder = root.appendingPathComponent("\u{FEFF}posts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "marked".write(to: folder.appendingPathComponent("\u{FEFF}a.md"), atomically: false, encoding: .utf8)

        let capture = try await WorkspaceDirectoryScanner().snapshotCapture(root: root)

        XCTAssertEqual(
            capture.snapshot.entries.map { Array($0.relativePath.utf8) },
            ["\u{FEFF}posts", "\u{FEFF}posts/\u{FEFF}a.md"].map { Array($0.utf8) }
        )
        let file = try capture.rootAuthority.location(relativePath: "\u{FEFF}posts/\u{FEFF}a.md")
        XCTAssertEqual(try MarkdownFileStore().loadResult(at: file).file.text, "marked")
    }

    func testContainmentRejectsEmbeddedNULInWorkspaceRelativePath() throws {
        let root = try makeTemporaryDirectory()
        let relativePath = "image\0.png"
        XCTAssertThrowsError(
            try WorkspaceRootContainment.containedURL(rootURL: root, relativePath: relativePath)
        ) { error in
            XCTAssertEqual(error as? WorkspaceRootContainmentError, .traversal(relativePath))
        }
    }

    func testSourcePathMayReachButNotEscapeTheWorkspaceRoot() throws {
        let root = try makeTemporaryDirectory()
        let contained = try WorkspaceRootContainment.containedURL(
            rootURL: root,
            baseDirectoryRelativePath: "",
            sourcePath: "images/../cover.png"
        )
        XCTAssertEqual(contained.workspaceRelativePath, "cover.png")

        let escape = "images/../../cover.png"
        XCTAssertThrowsError(try WorkspaceRootContainment.containedURL(
            rootURL: root,
            baseDirectoryRelativePath: "",
            sourcePath: escape
        )) { error in
            XCTAssertEqual(error as? WorkspaceRootContainmentError, .traversal(escape))
        }
    }

    func testRecentItemStoreDeduplicatesVarAndPrivateVarAliases() throws {
        let root = try makeTemporaryDirectory()
        let file = root.appendingPathComponent("note.md")
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        let path = file.path(percentEncoded: false)
        try XCTSkipUnless(path.hasPrefix("/var/") || path.hasPrefix("/private/var/"), "No second spelling of \(path)")
        let alias = path.hasPrefix("/var/") ? "/private" + path : String(path.dropFirst("/private".count))

        let suiteName = "Plainsong.RecentDedup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RecentItemStore(
            userDefaults: defaults,
            key: "recents",
            maximumItems: 5,
            resolveBookmark: { data in
                let path = String(decoding: data, as: UTF8.self)
                return .init(url: URL(fileURLWithPath: path), isStale: false)
            },
            makeBookmark: { url in Data(url.resolvingSymlinksInPath().path(percentEncoded: false).utf8) }
        )
        try store.save(file)
        try store.save(URL(fileURLWithPath: alias))
        XCTAssertEqual(try store.restore().count, 1)
    }

    func testASaveKeepsExtendedAttributesWithoutKnowingThePreviousContent() throws {
        let root = try makeTemporaryDirectory()
        let file = root.appendingPathComponent("post.md")
        try "initial".write(to: file, atomically: true, encoding: .utf8)
        let attrValue = Array("plainsong-tag".utf8)
        let rc = file.path.withCString { path in
            "com.example.plainsong.test".withCString { name in
                Darwin.setxattr(path, name, attrValue, attrValue.count, 0, 0)
            }
        }
        XCTAssertEqual(rc, 0)

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        let location = try authority.location(relativePath: "post.md")
        let outcome = try MarkdownFileStore().save(text: "updated", at: location, expecting: .existingOrMissing)
        guard case .committedAndDurable = outcome else {
            return XCTFail("Expected committedAndDurable, got \(outcome)")
        }

        var readBuf = [UInt8](repeating: 0, count: 64)
        let readLen = file.path.withCString { path in
            "com.example.plainsong.test".withCString { name in
                Darwin.getxattr(path, name, &readBuf, readBuf.count, 0, 0)
            }
        }
        XCTAssertEqual(readLen, attrValue.count)
        XCTAssertEqual(Array(readBuf.prefix(max(readLen, 0))), attrValue)
    }

    func testTheTrashReferenceOfASymbolicLinkNamesTheLink() throws {
        let directory = try makeTemporaryDirectory()
        let link = directory.appendingPathComponent("link.md")
        try Data("text".utf8).write(to: directory.appendingPathComponent("target.md"))
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target.md")
        XCTAssertEqual(try WorkspaceItemRecycleRequest(fileURL: link).resolvedFileURL().lastPathComponent, "link.md")
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceFileRuleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
