import CoreGraphics
import Foundation
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit
import XCTest

/// Follows the Markdown written for a file name to the image the thumbnail loads. Every file
/// has its own pixel width, so loading the wrong file shows up as the wrong number.
final class WorkspaceImageThumbnailEncodedPathTests: XCTestCase {
    private static let names = [
        "cat.png", "a\nb.png", "a%0Ab.png", "a\r\nb.png", "a%0D%0Ab.png", "a\\b.png", "a%5Cb.png",
        "a%20b.png", "100%.png", "100%25.png", "\nlead.png", "%0Alead.png",
        "a&b.png", "a&amp;b.png", "a&#10;b.png",
    ]

    func testInsertedImagesLoadTheirOwnFileWhenLookalikeNamesExist() async throws {
        for directory in ["", "assets"] {
            let root = try makeRoot()
            for (index, name) in Self.names.enumerated() {
                try writePNG(width: index + 10, at: path(name, in: directory), root: root)
            }
            for (index, name) in Self.names.enumerated() {
                let path = path(name, in: directory)
                try await assertInsertedImage(path, loadsWidth: index + 10, root: root)
            }
        }
    }

    func testInsertedImagesLoadWhenNoLookalikeExists() async throws {
        for (index, name) in Self.names.enumerated() {
            let root = try makeRoot()
            let path = path(name, in: "assets")
            try writePNG(width: index + 10, at: path, root: root)
            try await assertInsertedImage(path, loadsWidth: index + 10, root: root)
        }
    }

    /// The escaped percent sign keeps a deleted `a%0Ab.png` from showing the line-feed file.
    func testInsertedPercentNameStaysMissingWhenOnlyTheLineFeedFileExists() async throws {
        let root = try makeRoot()
        try writePNG(width: 10, at: "a\nb.png", root: root)
        let outcome = try await load(source: insertedSource(for: "a%0Ab.png"), root: root)
        XCTAssertEqual(outcome, .failed(.missingFile))
    }

    func testExistingDocumentKeepsTheThumbnailOfALiteralPercentName() async throws {
        let root = try makeRoot()
        try writePNG(width: 10, at: "posts/a%20b.png", root: root)
        let literalOnly = await load(source: "a%20b.png", directory: "posts", root: root)
        XCTAssertEqual(literalOnly.pixelWidth, 10)

        // The preview decodes the path, so with both files present the thumbnail agrees with it.
        try writePNG(width: 20, at: "posts/a b.png", root: root)
        let both = await load(source: "a%20b.png", directory: "posts", root: root)
        XCTAssertEqual(both.pixelWidth, 20)
        XCTAssertEqual(both.resolvedPath, "posts/a b.png")
    }

    func testMissingAndMalformedSourcesFallBackToTheLiteralPath() async throws {
        let root = try makeRoot()
        let missing = await load(source: "a%20b.png", root: root)
        XCTAssertEqual(missing, .failed(.missingFile))

        try writePNG(width: 10, at: "50%_a%20b.png", root: root)
        let malformed = await load(source: "50%_a%20b.png", root: root)
        XCTAssertEqual(malformed.pixelWidth, 10)
    }

    func testOnlyAMissingDecodedPathFallsBackToTheLiteralName() async throws {
        let root = try makeRoot()
        // A folder at the decoded path is not a missing file.
        try writePNG(width: 10, at: "a%20b.png", root: root)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("a b.png"),
            withIntermediateDirectories: false
        )
        let folder = await load(source: "a%20b.png", root: root)
        XCTAssertEqual(folder, .failed(.unreadableFile))

        // Neither is a link to a file that no longer exists.
        try writePNG(width: 10, at: "c%20d.png", root: root)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("c d.png"),
            withDestinationURL: root.appendingPathComponent("gone.png")
        )
        let dangling = await load(source: "c%20d.png", root: root)
        XCTAssertEqual(dangling, .failed(.unreadableFile))

        // Metadata that cannot be read is not a missing file.
        try writePNG(width: 10, at: "my%20pics/c.png", root: root)
        try writePNG(width: 20, at: "my pics/c.png", root: root)
        let locked = root.appendingPathComponent("my pics").path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        let denied = await load(source: "my%20pics/c.png", root: root)
        XCTAssertEqual(denied, .failed(.unreadableFile))

        // Nothing can exist below a regular file, so the literal name is used.
        try writePNG(width: 30, at: "x%20y/z.png", root: root)
        try Data().write(to: root.appendingPathComponent("x y"))
        let below = await load(source: "x%20y/z.png", root: root)
        XCTAssertEqual(below.pixelWidth, 30)
    }

    func testDecodedPathStaysInsideTheWorkspace() async throws {
        let parent = try makeRoot()
        let root = parent.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writePNG(width: 10, at: "secret.png", root: parent)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("a link.png"),
            withDestinationURL: parent.appendingPathComponent("secret.png")
        )
        let absolute = parent.appendingPathComponent("secret.png").path(percentEncoded: false)
        for source in [
            "..%2Fsecret.png", "%2E%2E/secret.png", "%2E%2E%2Fsecret.png", "x/..%2F..%2Fsecret.png",
            "a%20link.png", absolute.replacingOccurrences(of: "/", with: "%2F"),
        ] {
            let outcome = await load(source: source, root: root)
            XCTAssertEqual(outcome, .stayRaw(.outsideWorkspace), source)
        }
        // Whitespace is part of the decoded name: it is not trimmed into an absolute path.
        let spaced = await load(
            source: "%20" + absolute.replacingOccurrences(of: "/", with: "%2F"),
            root: root
        )
        XCTAssertEqual(spaced, .failed(.missingFile))
    }

    func testSchemeIsReadFromTheSourceAsWritten() async throws {
        let root = try makeRoot()
        for (source, reason) in [
            ("https://example.com/a%20b.png", MarkdownImageStayRawReason.remoteHTTPSource(scheme: "https")),
            ("file:///tmp/a%20b.png", .fileSource),
            ("data:image/png;base64,%20", .dataSource),
        ] {
            let outcome = await load(source: source, root: root)
            XCTAssertEqual(outcome, .stayRaw(reason), source)
        }
        // An encoded colon belongs to a local file name.
        try writePNG(width: 10, at: "note:cover.png", root: root)
        let colon = await load(source: "note%3Acover.png", root: root)
        XCTAssertEqual(colon.pixelWidth, 10)
    }
}

private extension WorkspaceImageThumbnailOutcome {
    var pixelWidth: Int? {
        guard case let .ready(thumbnail) = self else { return nil }
        return thumbnail.pixelWidth
    }

    var resolvedPath: String? {
        guard case let .ready(thumbnail) = self else { return nil }
        return thumbnail.resolvedWorkspaceRelativePath
    }
}

private extension WorkspaceImageThumbnailEncodedPathTests {
    func path(_ name: String, in directory: String) -> String {
        directory.isEmpty ? name : "\(directory)/\(name)"
    }

    func assertInsertedImage(
        _ path: String,
        loadsWidth width: Int,
        root: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let source = try insertedSource(for: path)
        let outcome = await load(source: source, root: root)
        XCTAssertEqual(outcome.pixelWidth, width, "\(path.debugDescription) as \(source)", file: file, line: line)
        XCTAssertEqual(
            outcome.resolvedPath.map { Data($0.utf8) },
            Data(path.utf8),
            source,
            file: file,
            line: line
        )
    }

    /// The text the editor hands to the loader: the path range of the inserted image's region.
    func insertedSource(for path: String) throws -> String {
        let markdown = SmartPaste.imageInsertion(relativePath: path)
        let storage = markdown as NSString
        let region = try XCTUnwrap(MarkdownInlineImageRegion(
            in: markdown,
            sourceRange: NSRange(location: 0, length: storage.length),
            altTextRange: NSRange(location: 2, length: 0),
            sourcePathRange: NSRange(location: 4, length: storage.length - 5)
        ), markdown)
        return storage.substring(with: region.sourcePathRange)
    }

    func load(source: String, directory: String = "", root: URL) async -> WorkspaceImageThumbnailOutcome {
        await WorkspaceImageThumbnailProvider().loadThumbnail(
            rootURL: root,
            documentDirectoryRelativePath: directory,
            source: source,
            maxPixelSize: 100
        )
    }

    func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-encoded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func writePNG(width: Int, at path: String, root: URL) throws {
        let url = root.appendingPathComponent(path, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ))
        try CGImageDestinationAddImage(destination, XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try (data as Data).write(to: url)
    }
}
