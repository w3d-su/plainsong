import Foundation
@testable import Plainsong
import PreviewKit
import XCTest

final class ExportPDFTransportTests: XCTestCase {
    func testInvalidControlFrameLengthsAreRejectedBeforeReadingTheBody() throws {
        for length: UInt64 in [0, UInt64(ExportPDFMessage.maximumFrameBytes + 1), .max] {
            let channel = try fileChannel()
            try withUnsafeBytes(of: length.bigEndian) { try channel.output.write(contentsOf: $0) }
            try channel.output.write(contentsOf: Data([1, 2, 3]))
            XCTAssertThrowsError(try channel.receive(ExportPDFMessage.self))
            XCTAssertEqual(try channel.input.offset(), 8)
        }
    }

    func testOversizedOutgoingFrameWritesNoHeader() throws {
        let channel = try fileChannel()
        let reason = String(repeating: "a", count: ExportPDFMessage.maximumFrameBytes)
        XCTAssertThrowsError(try channel.send(ExportPDFMessage.renderFailed(reason)))
        XCTAssertEqual(try channel.output.offset(), 0)
    }

    func testMalformedReadyRejectsBeforeConsumingPayload() throws {
        let invalid = [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -0.5, 0, 1, 1.1]
        for scale in invalid {
            try assertRefused(pages: [ExportPDFShrunkPage(pageNumber: 1, scale: scale)])
        }
        try assertRefused(pages: [ExportPDFShrunkPage(pageNumber: 0, scale: 0.5)])
        try assertRefused(pages: (1 ... ExportPDFMessage.maximumShrunkPages + 1).map {
            ExportPDFShrunkPage(pageNumber: $0, scale: 0.25)
        })
        for length in [-1, 0, ExportPDFMessage.maximumPDFBytes + 1, Int.max] {
            try assertRefused(bytes: length)
        }
        try assertRefused(omissions: -1)
    }

    func testValidMetadataSurvivesAndTrailingBytesDoNot() throws {
        let pages = [ExportPDFShrunkPage(pageNumber: 2, scale: 0.25)]
        let channel = try fileChannel()
        try channel.send(ExportPDFMessage.ready(bytes: 5, omissions: 1, shrunkPages: pages, timing: nil))
        try channel.output.write(contentsOf: Data("%PDF-".utf8))
        let artifact = try ExportPDFWorker().receive(on: channel, access: nil)
        XCTAssertEqual(artifact.shrunkPages, pages)
        XCTAssertEqual(artifact.omittedImageCount, 1)
        try channel.output.write(contentsOf: Data([0]))
        try channel.input.seek(toOffset: 0)
        XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil))
    }

    func testAssetRefusalsRoundTripWithoutCollapsingSizeOrContainment() throws {
        let channel = try fileChannel()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("image.png")
        let access = try XCTUnwrap(PreviewController.exportAssetContext(
            fileURL: directory.appendingPathComponent("note.md"), workspaceRootURL: nil
        ).makeExportAccess())
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 10 * 1024 * 1024 + 1)
        try handle.close()
        var budget = ExportPDFAssetBudget()
        let refusals: [(URL, PreviewAssetReadFailure)] = [
            (file, .tooLarge),
            (directory.deletingLastPathComponent(), .outsideRoot),
        ]
        for (url, reason) in refusals {
            try channel.send(budget.read(url, access: access))
            guard case let .failure(actual) = try channel.receive(ExportPDFAsset.self) else {
                return XCTFail("Unexpected image")
            }
            XCTAssertEqual(actual, reason)
        }
    }

    func testUnavailableRequestsAlsoConsumeTheBudget() throws {
        var budget = ExportPDFAssetBudget()
        let url = URL(fileURLWithPath: "/unused.png")
        for _ in 0 ..< 8192 {
            _ = try budget.read(url, access: nil)
        }
        XCTAssertThrowsError(try budget.read(url, access: nil))
    }

    private func assertRefused(bytes: Int = 5, omissions: Int = 0, pages: [ExportPDFShrunkPage] = []) throws {
        let channel = try fileChannel()
        try channel.send(ExportPDFMessage.ready(bytes: bytes, omissions: omissions, shrunkPages: pages, timing: nil))
        let payloadOffset = try channel.output.offset()
        try channel.output.write(contentsOf: Data("%PDF-".utf8))
        XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil))
        XCTAssertEqual(try channel.input.offset(), payloadOffset)
    }

    /// Independent file offsets let us verify rejection before an advertised body
    /// without hanging a test on a pipe or allocating an oversized payload.
    private func fileChannel() throws -> ExportPDFTransport {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try ExportPDFTransport(input: FileHandle(forReadingFrom: file), output: FileHandle(forWritingTo: file))
    }
}
