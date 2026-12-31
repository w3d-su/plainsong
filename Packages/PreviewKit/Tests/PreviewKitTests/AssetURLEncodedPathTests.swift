import CoreGraphics
import Foundation
import ImageIO
import MarkdownCore
@testable import PreviewKit
import UniformTypeIdentifiers
import XCTest

/// Loads the image the preview shows for the Markdown written for a file name. Every file has
/// its own pixel width. `asset-path.test.ts` covers the step between the two: these
/// destinations reach the asset URL unchanged.
final class AssetURLEncodedPathTests: XCTestCase {
    func testInsertedImagesResolveToTheirOwnFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-asset-\(UUID().uuidString)", isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let names = [
            "cat.png", "a\nb.png", "a%0Ab.png", "a\r\nb.png", "a%0D%0Ab.png", "a\\b.png", "a%5Cb.png",
            "a%20b.png", "100%.png", "100%25.png", "a&b.png", "a&amp;b.png",
        ]
        for (index, name) in names.enumerated() {
            try writePNG(width: index + 10, to: assets.appendingPathComponent(name, isDirectory: false))
        }

        let resolver = AssetURLResolver(allowedRoot: root)
        for (index, name) in names.enumerated() {
            let markdown = SmartPaste.imageInsertion(relativePath: "assets/\(name)")
            let destination = markdown.dropFirst("![](".count).dropLast()
            let url = try XCTUnwrap(URL(string: "asset://\(destination)?plainsong-root=test"), markdown)
            let asset = try AssetURLPolicy.loadAsset(at: resolver.resolve(url))
            XCTAssertEqual(pixelWidth(of: asset.data), index + 10, markdown)
        }
    }
}

private extension AssetURLEncodedPathTests {
    func pixelWidth(of data: Data) -> Int? {
        CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }?
            .width
    }

    func writePNG(width: Int, to url: URL) throws {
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
