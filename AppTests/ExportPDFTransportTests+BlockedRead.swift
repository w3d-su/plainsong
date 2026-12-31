import Foundation
import MarkdownCore
import os
@testable import Plainsong
import PreviewKit
import XCTest

/// An injected read that waits stands in for a volume or a cloud file that does not answer.
extension ExportPDFTransportTests {
    func testAStopEndsTheWaitForABlockedImageRead() throws {
        // The 180-second watchdog calls `stop` with the second reason.
        for reason in [ExportHTMLStopReason.documentChanged, .renderFailed(reason: "renderer-deadline")] {
            try assertABlockedReadEnds(with: reason) { $0.stop(reason) }
        }
        try assertABlockedReadEnds(with: .cancelled) { $0.stopForTermination() }
    }

    func testTheReadLimitEndsTheWaitForABlockedImageRead() throws {
        try assertABlockedReadEnds(with: .renderFailed(reason: "timeout"), readTimeout: .milliseconds(50))
    }

    func testAnAbandonedReadDoesNotDelayTheNextExportAndFreesItsBytes() throws {
        let release = DispatchSemaphore(value: 0)
        let freed = DispatchSemaphore(value: 0)
        let stalled = ExportPDFWorker(readTimeout: .milliseconds(50), loadAsset: { url, _ in
            release.wait()
            let count = 1024 * 1024
            guard let bytes = calloc(count, 1) else { throw CocoaError(.fileReadUnknown) }
            return (url, Data(bytesNoCopy: bytes, count: count, deallocator: .custom { pointer, _ in
                free(pointer)
                freed.signal()
            }))
        })
        let image = Data("The next image".utf8)
        let next = ExportPDFWorker(loadAsset: { url, _ in (url, image) })
        let html = Data("<!DOCTYPE html>\n<html></html>\n".utf8)
        let access = try XCTUnwrap(oneImageRequest.assets.makeExportAccess())
        let replies = try fileChannel()
        let stalledChannel = try ExportPDFTransport(input: oneImageReply(html).input, output: fileChannel().output)
        let nextChannel = try ExportPDFTransport(input: oneImageReply(html).input, output: replies.output)

        let first = BackgroundExport {
            try stalled.receive(on: stalledChannel, access: access, version: 11, format: .html)
        }.result(within: 5)
        // The first read is still blocked here.
        let second = BackgroundExport {
            try next.receive(on: nextChannel, access: access, version: 11, format: .html)
        }.result(within: 5)
        release.signal() // Always free the reader.

        XCTAssertEqual(freed.wait(timeout: .now() + .seconds(5)), .success, "Late bytes must not stay in memory")
        if case let .failure(error)? = first {
            XCTAssertEqual(error as? ExportHTMLStopReason, .renderFailed(reason: "timeout"))
        } else {
            XCTFail("The blocked read kept the first export waiting")
        }
        XCTAssertEqual(try XCTUnwrap(second, "The next export waited for the blocked read").get().data, html)
        guard case let .image(_, delivered) = try replies.receive(ExportPDFAsset.self) else {
            return XCTFail("The next export did not get its image")
        }
        XCTAssertEqual(delivered, image)
    }

    private func assertABlockedReadEnds(
        with reason: ExportHTMLStopReason,
        readTimeout: DispatchTimeInterval = .seconds(60),
        stop: (ExportPDFWorker) -> Void = { _ in },
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let reading = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let worker = ExportPDFWorker(readTimeout: readTimeout, loadAsset: { _, _ in
            reading.signal()
            release.wait()
            throw CocoaError(.fileReadUnknown)
        })
        let request = oneImageRequest
        let frame = try XCTUnwrap(oneImageReply().input.readToEnd()).base64EncodedString()
        let renderer = Process()
        renderer.executableURL = URL(fileURLWithPath: "/bin/sh")
        renderer.arguments = ["-c", "printf %s \"$1\" | /usr/bin/base64 -D; exec /bin/sleep 30", "fixture", frame]
        let export = BackgroundExport { try worker.run(request, with: renderer) }
        defer {
            // Always free the reader and the fixture process, also when the wait never ended.
            release.signal()
            worker.stop()
        }
        XCTAssertEqual(reading.wait(timeout: .now() + .seconds(10)), .success, file: file, line: line)
        stop(worker)
        guard case let .failure(error)? = export.result(within: 5) else {
            return XCTFail("The blocked read kept the export waiting", file: file, line: line)
        }
        XCTAssertEqual(error as? ExportHTMLStopReason, reason, file: file, line: line)
        XCTAssertFalse(worker.isRunning, file: file, line: line)
    }

    private var oneImageRequest: ExportPDFRequest {
        let note = FileManager.default.temporaryDirectory.appendingPathComponent("note.md")
        return ExportPDFRequest(
            output: .html, text: "![a](a.png)", version: 11, fileKind: .markdown, fileURL: note,
            assets: PreviewController.exportAssetContext(fileURL: note, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
    }

    /// What the renderer sends for one image, then the finished document if there is one.
    private func oneImageReply(_ html: Data? = nil) throws -> ExportPDFTransport {
        let channel = try fileChannel()
        try channel.send(ExportPDFMessage.asset(
            FileManager.default.temporaryDirectory.appendingPathComponent("a.png")
        ))
        if let html {
            try channel.send(ExportPDFMessage.ready(
                version: 11, bytes: html.count, omissions: 0, shrunkPages: [], timing: nil
            ))
            try channel.output.write(contentsOf: html)
        }
        return channel
    }
}

/// Runs on its own queue, so a wait that never ends fails a test instead of hanging it.
private final class BackgroundExport: Sendable {
    private let ended = DispatchSemaphore(value: 0)
    private let outcome = OSAllocatedUnfairLock<Result<ExportRenderArtifact, any Error>?>(initialState: nil)

    init(_ work: @escaping @Sendable () throws -> ExportRenderArtifact) {
        DispatchQueue(label: "app.plainsong.tests.blocked-read", qos: .userInitiated).async { [ended, outcome] in
            let result = Result { try work() }
            outcome.withLock { $0 = result }
            ended.signal()
        }
    }

    /// Nil when the work is still waiting.
    func result(within seconds: Int) -> Result<ExportRenderArtifact, any Error>? {
        _ = ended.wait(timeout: .now() + .seconds(seconds))
        return outcome.withLock { $0 }
    }
}
