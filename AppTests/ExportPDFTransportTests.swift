import Foundation
import MarkdownCore
import os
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

    func testRendererReportsTheOutputLimitBeforeAnnouncingReadiness() throws {
        for (format, product, limit) in [
            (ExportRendererOutput.html, ExportCommandProduct.html, 64), (.pdf, .pdf, 128),
        ] {
            let bytes = limit * 1024 * 1024
            XCTAssertNil(format.sizeFailure(forByteCount: bytes))
            guard case let .renderFailed(reason) = try XCTUnwrap(format.sizeFailure(forByteCount: bytes + 1)) else {
                return XCTFail("Oversized output must fail before transfer")
            }
            XCTAssertEqual(reason, "\(format.rawValue)-too-large")
            let (group, detail) = ExportHTMLNoticeMapper.renderFailureDetail(reason, product: product)
            XCTAssertEqual(group, .resourceFailed)
            XCTAssertTrue(detail.contains("\(limit) MiB"))
        }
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
        for length in [-1, 0, ExportRendererOutput.pdf.maximumBytes + 1, Int.max] {
            try assertRefused(bytes: length)
        }
        try assertRefused(omissions: -1)
    }

    func testOnlyTheCompletedVersionAuthorizesAnArtifactForEitherProduct() throws {
        let currentTiming = PreviewRenderTiming(renderID: 1, version: 11, sentUptime: 1, completedUptime: 2)
        let strayTiming = PreviewRenderTiming(renderID: 1, version: 12, sentUptime: 1, completedUptime: 2)
        for format in [ExportRendererOutput.html, .pdf] {
            let data = Data((format == .html ? "<!DOCTYPE html>\n<html>書</html>\n" : "%PDF-1.7\n%%EOF\n").utf8)
            for timing in [nil, strayTiming, currentTiming] {
                let channel = try fileChannel()
                try channel.send(ExportPDFMessage.ready(
                    version: 11, bytes: data.count, omissions: 0, shrunkPages: [], timing: timing
                ))
                try channel.output.write(contentsOf: data)
                let artifact = try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format)
                XCTAssertEqual(artifact.data, data)
                XCTAssertEqual(artifact.timing, timing == currentTiming ? timing : nil)
            }
            let channel = try fileChannel()
            try channel.send(ExportPDFMessage.ready(
                version: 12, bytes: data.count, omissions: 0, shrunkPages: [], timing: currentTiming
            ))
            let offset = try channel.output.offset()
            try channel.output.write(contentsOf: data)
            XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format))
            XCTAssertEqual(try channel.input.offset(), offset)
        }
    }

    func testReadyRequiresARevisionEvenWhenTimingWouldMatch() throws {
        let message: [String: [String: Any]] = ["ready": ["bytes": 15, "omissions": 0, "shrunkPages": [],
                                                          "timing": [
                                                              "renderID": 1,
                                                              "version": 11,
                                                              "sentUptime": 1,
                                                              "completedUptime": 2,
                                                          ]]]
        let plist = try PropertyListSerialization.data(fromPropertyList: message, format: .binary, options: 0)
        XCTAssertThrowsError(try PropertyListDecoder().decode(ExportPDFMessage.self, from: plist))
    }

    func testValidMetadataSurvivesAndTrailingBytesDoNot() throws {
        let pages = [ExportPDFShrunkPage(pageNumber: 2, scale: 0.25)]
        let channel = try fileChannel()
        let data = Data("%PDF-1.7\n%%EOF\n".utf8)
        try channel.send(ExportPDFMessage.ready(
            version: 11,
            bytes: data.count,
            omissions: 1,
            shrunkPages: pages,
            timing: nil
        ))
        try channel.output.write(contentsOf: data)
        let artifact = try ExportPDFWorker().receive(on: channel, access: nil, version: 11)
        XCTAssertEqual(artifact.shrunkPages, pages)
        XCTAssertEqual(artifact.omittedImageCount, 1)
        try channel.output.write(contentsOf: Data([0]))
        try channel.input.seek(toOffset: 0)
        XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11))
    }

    func testHostRejectsWrongProductTruncatedBodyAndInvalidHTML() throws {
        let html = Data("<!DOCTYPE html>\n<html></html>\n".utf8)
        let pdf = Data("%PDF-1.7\n%%EOF\n".utf8)
        XCTAssertTrue(ExportRendererOutput.html.accepts(html))
        XCTAssertTrue(ExportRendererOutput.pdf.accepts(pdf))
        XCTAssertFalse(ExportRendererOutput.pdf.accepts(html))
        XCTAssertFalse(ExportRendererOutput.html.accepts(pdf))
        XCTAssertFalse(ExportRendererOutput.pdf.accepts(pdf.dropLast(2)))
        XCTAssertFalse(ExportRendererOutput.html.accepts(html.dropLast()))
        var invalidHTML = html
        invalidHTML[17] = 0xFF
        XCTAssertFalse(ExportRendererOutput.html.accepts(invalidHTML))
        let channel = try fileChannel()
        try channel.send(ExportPDFMessage.ready(version: 11, bytes: html.count, omissions: 0,
                                                shrunkPages: [.init(pageNumber: 1, scale: 0.5)], timing: nil))
        try channel.output.write(contentsOf: html)
        XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: .html))
    }

    func testHTMLValidationHandlesMultibyteCharactersAndMalformedEncodings() {
        // Split a four-byte scalar across the transport's 64 KiB read boundary.
        let header = Data("<!DOCTYPE html>\n<html>".utf8)
        let head = header + Data(repeating: 65, count: 64 * 1024 - header.count - 2)
        let tail = Data("</html>\n".utf8)
        let valid = head + Data("📝中文é".utf8) + tail
        XCTAssertTrue(ExportRendererOutput.html.accepts(valid))
        XCTAssertTrue(valid.withUnsafeBytes(ExportRendererOutput.validateUTF8Scalars))
        for invalid: [UInt8] in [[0x80], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80],
                                 [0xE2, 0x82], [0xF0, 0x9F, 0x93, 0x41]]
        {
            let malformed = head + Data(invalid) + tail
            XCTAssertFalse(ExportRendererOutput.html.accepts(malformed))
            XCTAssertFalse(malformed.withUnsafeBytes(ExportRendererOutput.validateUTF8Scalars))
        }
    }

    func testEmptyArtifactUsesTheRequestedProduct() throws {
        for format in [ExportRendererOutput.html, .pdf] {
            let channel = try fileChannel()
            try channel.send(ExportPDFMessage.ready(version: 11, bytes: 0, omissions: 0, shrunkPages: [], timing: nil))
            let expected: ExportHTMLStopReason = format == .pdf
                ? .captureFailed(.emptyDocument) : .renderFailed(reason: "empty-html")
            XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11, format: format)) {
                XCTAssertEqual($0 as? ExportHTMLStopReason, expected)
            }
        }
    }

    func testLaunchFailureLeavesNoActiveWorkerOrTerminationHandler() {
        let request = ExportPDFRequest(
            output: .pdf, text: "# Launch", version: 1, fileKind: .markdown, fileURL: nil,
            assets: PreviewController.exportAssetContext(fileURL: nil, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
        let renderer = Process()
        renderer.executableURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let worker = ExportPDFWorker()
        XCTAssertThrowsError(try worker.run(request, with: renderer))
        XCTAssertNil(renderer.terminationHandler)
        XCTAssertFalse(worker.isRunning)
    }

    func testEarlyExitAndSignalAreReportedEvenWhenTheOutputPipeClosesFirst() throws {
        let request = ExportPDFRequest(
            output: .html, text: "# Exit", version: 11, fileKind: .markdown, fileURL: nil,
            assets: PreviewController.exportAssetContext(fileURL: nil, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
        for (script, reason) in [
            ("exec 1>&-; /bin/sleep 0.05; exit 23", "renderer-exited(status=23)"),
            ("kill -KILL $$", "renderer-exited(signal=9)"),
        ] {
            let renderer = Process()
            renderer.executableURL = URL(fileURLWithPath: "/bin/sh")
            renderer.arguments = ["-c", script]
            let worker = ExportPDFWorker()
            XCTAssertThrowsError(try worker.run(request, with: renderer)) {
                XCTAssertEqual($0 as? ExportHTMLStopReason, .renderFailed(reason: reason))
            }
            XCTAssertFalse(worker.isRunning)
        }
    }

    func testExitRequestDoesNotHoldTheLockThatReadersNeed() throws {
        final class Probe: Sendable {
            let worker = OSAllocatedUnfairLock<ExportPDFWorker?>(initialState: nil)
            let answered = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        }
        let probe = Probe()
        let worker = ExportPDFWorker(timeout: .milliseconds(20)) { process in
            // Read from another thread: the lock is not recursive, so taking it twice here would trap.
            // Not with `Thread.detachNewThread`: CI's Swift 6.1 makes its closure `@MainActor` here, and it traps.
            // Same priority as this thread, so it does not wait on a lower one.
            let read = DispatchWorkItem { _ = probe.worker.withLock { $0 }?.isRunning }
            DispatchQueue(label: "app.plainsong.tests.exit-reader", qos: .userInitiated).async(execute: read)
            let result = read.wait(timeout: .now() + .seconds(5)) == .success
            probe.answered.withLock { $0 = result }
            process.terminate()
        }
        probe.worker.withLock { $0 = worker }
        defer { probe.worker.withLock { $0 = nil } }
        let request = ExportPDFRequest(
            output: .html, text: "# Stop", version: 11, fileKind: .markdown, fileURL: nil,
            assets: PreviewController.exportAssetContext(fileURL: nil, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
        let renderer = Process()
        renderer.executableURL = URL(fileURLWithPath: "/bin/sleep")
        renderer.arguments = ["30"]
        XCTAssertThrowsError(try worker.run(request, with: renderer)) {
            XCTAssertEqual($0 as? ExportHTMLStopReason, .renderFailed(reason: "renderer-deadline"))
        }
        XCTAssertEqual(probe.answered.withLock { $0 }, true)
        XCTAssertFalse(worker.isRunning)
    }

    func testSuccessfulExitWithoutACompleteReplyIsStillCorrupt() throws {
        let request = ExportPDFRequest(
            output: .pdf, text: "# Incomplete", version: 11, fileKind: .markdown, fileURL: nil,
            assets: PreviewController.exportAssetContext(fileURL: nil, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
        let renderer = Process()
        renderer.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Read the header and one byte of the small request before closing stdin.
        // Otherwise the parent can encounter EPIPE before reading the partial frame.
        renderer.arguments = ["-c", "/bin/dd of=/dev/null bs=1 count=9 && printf abc"]
        XCTAssertThrowsError(try ExportPDFWorker().run(request, with: renderer)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadCorruptFile)
        }
    }

    func testAbnormalExitDiscardsEvenACompleteReply() throws {
        let request = ExportPDFRequest(
            output: .html, text: "# Exit", version: 11, fileKind: .markdown, fileURL: nil,
            assets: PreviewController.exportAssetContext(fileURL: nil, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
        let channel = try fileChannel()
        let html = Data("<!DOCTYPE html>\n<html></html>\n".utf8)
        try channel.send(ExportPDFMessage.ready(
            version: request.version, bytes: html.count, omissions: 0, shrunkPages: [], timing: nil
        ))
        try channel.output.write(contentsOf: html)
        let reply = try XCTUnwrap(channel.input.readToEnd()).base64EncodedString()
        let renderer = Process()
        renderer.executableURL = URL(fileURLWithPath: "/bin/sh")
        renderer.arguments = [
            "-c", "/bin/dd of=/dev/null bs=1 count=9 && printf %s \"$1\" | /usr/bin/base64 -D && exit 17", "fixture",
            reply,
        ]
        XCTAssertThrowsError(try ExportPDFWorker().run(request, with: renderer)) {
            XCTAssertEqual($0 as? ExportHTMLStopReason, .renderFailed(reason: "renderer-exited(status=17)"))
        }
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
        XCTAssertThrowsError(try budget.read(url, access: nil)) {
            XCTAssertEqual($0 as? ExportHTMLStopReason, .imageRequestLimit)
        }
    }

    @MainActor
    func testAssetProxyRejectsSVGAndDisguisedLinks() throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let access = try XCTUnwrap(PreviewController.exportAssetContext(
            fileURL: fixture.session.fileURL, workspaceRootURL: fixture.root
        ).makeExportAccess())
        let svg = fixture.root.appendingPathComponent("vector.SVG")
        let link = fixture.root.appendingPathComponent("alias.png")
        let pixel = fixture.root.appendingPathComponent("assets/pixel.png")
        try Data("<svg/>".utf8).write(to: svg)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: svg)
        var rejected = [svg, link]
        for name in ["alias.svg", "alias.txt", "extensionless"] {
            let alias = fixture.root.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: pixel)
            rejected.append(alias)
        }
        let bytes = try Data(contentsOf: pixel)
        var budget = ExportPDFAssetBudget(remainingBytes: bytes.count)
        for url in rejected {
            guard case .failure(.unsupportedType) = try budget.read(url, access: access) else {
                return XCTFail("Unexpected asset reply for \(url.lastPathComponent)")
            }
        }
        let allowed = fixture.root.appendingPathComponent("allowed.JpG")
        try FileManager.default.createSymbolicLink(at: allowed, withDestinationURL: pixel)
        guard case let .image(target, payload) = try budget.read(allowed, access: access) else {
            return XCTFail("Rejected aliases must leave the byte budget available for a legal symlink")
        }
        XCTAssertEqual(target, pixel.resolvingSymlinksInPath())
        XCTAssertEqual(payload, bytes)
    }

    @MainActor
    func testRepeatedImageTransfersCountAgainstTheByteLimit() throws {
        let support = ExportHTMLCommandAppTests()
        let fixture = try support.makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.root.appendingPathComponent("assets/pixel.png")
        let access = try XCTUnwrap(PreviewController.exportAssetContext(
            fileURL: fixture.session.fileURL, workspaceRootURL: fixture.root
        ).makeExportAccess())
        let data = try Data(contentsOf: file)
        var budget = ExportPDFAssetBudget(remainingBytes: data.count)
        guard case let .image(_, payload) = try budget.read(file, access: access) else {
            return XCTFail("The last allowed image must succeed")
        }
        XCTAssertEqual(payload, data)
        XCTAssertThrowsError(try budget.read(file, access: access)) {
            XCTAssertEqual($0 as? ExportHTMLStopReason, .imageTransferLimit)
        }
    }

    private func assertRefused(bytes: Int = 5, omissions: Int = 0, pages: [ExportPDFShrunkPage] = []) throws {
        let channel = try fileChannel()
        try channel.send(ExportPDFMessage.ready(
            version: 11,
            bytes: bytes,
            omissions: omissions,
            shrunkPages: pages,
            timing: nil
        ))
        let payloadOffset = try channel.output.offset()
        try channel.output.write(contentsOf: Data("%PDF-".utf8))
        XCTAssertThrowsError(try ExportPDFWorker().receive(on: channel, access: nil, version: 11))
        XCTAssertEqual(try channel.input.offset(), payloadOffset)
    }

    /// Independent file offsets let us verify rejection before an advertised body
    /// without hanging a test on a pipe or allocating an oversized payload.
    func fileChannel() throws -> ExportPDFTransport {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try ExportPDFTransport(input: FileHandle(forReadingFrom: file), output: FileHandle(forWritingTo: file))
    }
}
