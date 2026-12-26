import Foundation
@testable import Plainsong
import PreviewKit
import XCTest

extension ExportPDFTransportTests {
    func testOversizedArtifactSendsOnlyTheProductSpecificFailure() throws {
        for format in [ExportRendererOutput.html, .pdf] {
            // Map a sparse file so exercising the real sender needs no large buffer.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data().write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(format.maximumBytes + 1))
            try handle.close()
            let data = try Data(contentsOf: file, options: .alwaysMapped)
            let artifact = ExportRenderArtifact(data: data, omittedImageCount: 0, shrunkPages: [], timing: nil)
            let channel = try fileChannel()
            try channel.sendArtifact(artifact, for: format, version: 11)
            XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format)) {
                XCTAssertEqual($0 as? ExportHTMLStopReason, .renderFailed(reason: "\(format.rawValue)-too-large"))
            }
            XCTAssertEqual(try channel.input.offset(), try channel.output.offset(), "No payload after a refusal")
        }
    }

    func testOversizedReadyIsRejectedBeforeReadingEitherProduct() throws {
        for format in [ExportRendererOutput.html, .pdf] {
            let channel = try fileChannel()
            // Bypass the sender's limit to exercise the host independently.
            try channel.send(ExportPDFMessage.ready(
                version: 11, bytes: format.maximumBytes + 1, omissions: 0, shrunkPages: [], timing: nil
            ))
            let payloadOffset = try channel.output.offset()
            try channel.output.write(contentsOf: Data([1]))
            XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format)) {
                XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadCorruptFile)
            }
            XCTAssertEqual(try channel.input.offset(), payloadOffset)
        }
    }

    func testReadyAtTheInclusiveLimitStartsReadingButRejectsATruncatedBody() throws {
        for format in [ExportRendererOutput.html, .pdf] {
            let channel = try fileChannel()
            try channel.send(ExportPDFMessage.ready(
                version: 11, bytes: format.maximumBytes, omissions: 0, shrunkPages: [], timing: nil
            ))
            // A one-byte body distinguishes an accepted length from a rejected
            // header without writing a full 64 or 128 MiB document.
            try channel.output.write(contentsOf: Data([1]))
            XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format)) {
                guard case ExportPDFStreamError.unexpectedEOF = $0 else {
                    return XCTFail("Expected a truncated payload at the inclusive limit, got \($0)")
                }
            }
            XCTAssertEqual(try channel.input.offset(), try channel.output.offset())
        }
    }

    func testReadyArtifactRoundTripsBytesAndMetadataForBothProducts() throws {
        let timing = PreviewRenderTiming(renderID: 7, version: 11, sentUptime: 1, completedUptime: 2)
        for format in [ExportRendererOutput.html, .pdf] {
            let channel = try fileChannel()
            let data = Data((format == .html ? "<!DOCTYPE html>\n<html>書</html>\n" : "%PDF-1.7\n%%EOF\n").utf8)
            let pages = format == .pdf ? [ExportPDFShrunkPage(pageNumber: 1, scale: 0.5)] : []
            let artifact = ExportRenderArtifact(data: data, omittedImageCount: 2, shrunkPages: pages, timing: timing)
            try channel.sendArtifact(artifact, for: format, version: 11)
            let received = try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format)
            XCTAssertEqual(received.data, data)
            XCTAssertEqual(received.omittedImageCount, 2)
            XCTAssertEqual(received.shrunkPages, pages)
            XCTAssertEqual(received.timing, timing)
        }
    }
}
