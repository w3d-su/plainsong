#if os(macOS)
    import AppKit
#endif
import MarkdownCore
@testable import PreviewKit
import XCTest

/// Export PR F: `renderForExport(_:)` is the public exact-`renderComplete` wait the App's
/// dedicated offscreen export controller uses before `exportHTML(matchingRenderID:)`.
@MainActor
final class ExportRenderLifecycleTests: XCTestCase {
    private var support: ExportHTMLTestSupport {
        ExportHTMLTestSupport(owner: self)
    }

    func testRenderQueuedBeforeReadyCompletesAtItsExactIDAndFeedsExportHTML() async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        controller.setAllowsRemoteImages(false)
        controller.setTheme("dark")

        let result = await controller.renderForExport(change("# Exact Export Render\n"))
        guard case let .completed(renderID, _) = result else {
            return XCTFail("Expected an exact render completion, got \(result)")
        }
        XCTAssertEqual(controller.scrollDeliveryState.completedRenderID, renderID)
        XCTAssertNil(controller.pendingExportRender)
        XCTAssertEqual(controller.renderDispatch.lastSent?.isExport, true)

        let export = await controller.exportHTML(matchingRenderID: renderID)
        guard case let .ready(html, _, exportedRenderID) = export else {
            return XCTFail("Expected ready HTML, got \(export)")
        }
        XCTAssertEqual(exportedRenderID, renderID)
        XCTAssertTrue(html.contains("Exact Export Render"))
    }

    func testRenderAfterDispatchWatchdogStillExportsTheCompletedVersion() async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        try await support.waitUntil("preview bridge ready") { controller.isReady }
        controller.renderWatchdogNanoseconds = 20_000_000
        var timings: [PreviewRenderTiming] = []
        controller.renderTimingObserver = { timings.append($0) }
        // Hold only the render. Release it after Swift has actually freed the dispatch slot.
        _ = try await PreviewHostedTestWait.javascript("""
        const forward = window.PlainsongBridge.receive.bind(window.PlainsongBridge);
        window.PlainsongBridge.receive = message => {
            if (message.name === "render") window.releaseRender = () => forward(message);
            else forward(message);
        };
        null
        """, in: controller.webView)
        let source = DocumentTextChange(text: "# Slow export", version: 73, fileKind: .markdown, fileURL: nil)
        let task = Task { await controller.renderForExport(source) }
        defer { task.cancel() }
        try await support.waitUntil("watchdog releases the pending render") {
            controller.pendingExportRender != nil && controller.renderDispatch.lastSent != nil
                && controller.renderDispatch.inFlightRenderID == nil
        }
        let renderID = try XCTUnwrap(controller.pendingExportRender?.renderID)
        XCTAssertNil(controller.renderDispatch.inFlightSentUptime)
        _ = try await PreviewHostedTestWait.javascript("window.releaseRender(); null", in: controller.webView)
        let result = await task.value
        XCTAssertEqual(result, .completed(renderID: renderID, version: 73))
        XCTAssertTrue(timings.isEmpty)
        guard case let .ready(html, _, _) = await controller.exportHTML(matchingRenderID: renderID) else {
            return XCTFail("The export barrier must still accept the delayed render")
        }
        XCTAssertTrue(html.contains("Slow export"))
    }

    func testSynchronousDeliveryFailureFindsTheRegisteredWaiter() async throws {
        let controller = PreviewController(previewIndexURL: nil)
        defer { controller.invalidate() }
        controller.receive(.ready(ReadyPayload(protocolVersion: PreviewBridge.protocolVersion)))
        controller.bridgeTransportOverrideForTesting = { _, completion in completion?(false) }
        let result = await controller.renderForExport(change("not delivered"))
        let sent = try XCTUnwrap(controller.renderDispatch.lastSent)
        XCTAssertEqual(result, .failed(reason: "render-script-failed", renderID: sent.renderID))
        XCTAssertNil(controller.pendingExportRender)
        XCTAssertNil(controller.renderDispatch.inFlightRenderID)
    }

    func testSynchronousCompletionCannotOvertakeAnExpiredRenderDeadline() async throws {
        let controller = PreviewController(previewIndexURL: nil)
        defer { controller.invalidate() }
        controller.receive(.ready(ReadyPayload(protocolVersion: PreviewBridge.protocolVersion)))
        controller.exportTimeoutNanoseconds = 0
        controller.bridgeTransportOverrideForTesting = { [weak controller] message, completion in
            guard case .render = message, let controller, let pending = controller.pendingExportRender else {
                return XCTFail("Render was delivered without an installed waiter")
            }
            controller.receive(.renderComplete(RenderCompletePayload(
                renderID: pending.renderID, version: pending.version, blockCount: 1
            )))
            completion?(true)
        }
        let result = await controller.renderForExport(change("expired before the timeout task could run"))
        let sent = try XCTUnwrap(controller.renderDispatch.lastSent)
        XCTAssertEqual(result, .failed(reason: "timeout", renderID: sent.renderID))
        XCTAssertNil(controller.pendingExportRender)
    }

    func testSupersededDeliveryFailureCannotCancelANewerExport() async throws {
        let controller = PreviewController(previewIndexURL: nil)
        defer { controller.invalidate() }
        controller.receive(.ready(ReadyPayload(protocolVersion: PreviewBridge.protocolVersion)))
        var failures: [() -> Void] = []
        controller.bridgeTransportOverrideForTesting = { message, completion in
            if case .render = message, let completion { failures.append { completion(false) } }
        }
        let first = Task { await controller.renderForExport(change("old")) }
        try await support.waitUntil("first request delivered") { failures.count == 1 }
        let old = try XCTUnwrap(controller.pendingExportRender)
        controller.renderDidSettle(old.renderID)
        let second = Task { await controller.renderForExport(change("new")) }
        try await support.waitUntil("second request delivered") { failures.count == 2 }
        let current = try XCTUnwrap(controller.pendingExportRender)
        failures[0]()
        XCTAssertEqual(controller.pendingExportRender?.renderID, current.renderID)
        XCTAssertEqual(controller.renderDispatch.inFlightRenderID, current.renderID)
        failures[1]()
        let prior = await first.value
        let latest = await second.value
        XCTAssertEqual(prior, .failed(reason: "render-superseded", renderID: old.renderID))
        XCTAssertEqual(latest, .failed(reason: "render-script-failed", renderID: current.renderID))
    }

    func testRejectedExportPromiseFailsItsOwnRenderWithoutWaitingForTheDeadline() async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        try await support.waitUntil("preview bridge ready") { controller.isReady }
        _ = try await PreviewHostedTestWait.javascript("""
        window.PlainsongBridge.receive = async message => {
            if (message.name === "render") throw new Error("test failure");
        };
        null
        """, in: controller.webView)
        let result = await controller.renderForExport(change("rejected"))
        let sent = try XCTUnwrap(controller.renderDispatch.lastSent)
        XCTAssertEqual(result, .failed(reason: "render-script-failed", renderID: sent.renderID))
        XCTAssertNil(controller.pendingExportRender)
        XCTAssertNil(controller.renderDispatch.inFlightRenderID)
        XCTAssertNil(controller.scrollDeliveryState.completedRenderID)
    }

    func testExportPromiseCannotCompleteTheWaitWithoutRenderComplete() async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        try await support.waitUntil("preview bridge ready") { controller.isReady }
        _ = try await PreviewHostedTestWait.javascript("""
        window.PlainsongBridge.receive = async message => {
            if (message.name === "render") window.exportSeen = message.payload.isExport;
        };
        null
        """, in: controller.webView)
        let source = change("waiting")
        let context = PreviewAssetContext(allowedRoot: nil, baseDir: nil)
        let task = Task { await controller.renderForExport(source, assetContext: context) }
        defer { task.cancel() }
        try await support.waitUntil("export payload received") {
            try await PreviewHostedTestWait.javascript("window.exportSeen === true", in: controller.webView)
                as? Bool == true
        }
        let pending = try XCTUnwrap(controller.pendingExportRender)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .failed(reason: "cancelled", renderID: pending.renderID))
    }

    func testMatchingRenderIDWithIncorrectVersionFailsTheWait() async throws {
        try await assertPendingRenderFails(reason: "stale-or-missing-render") { controller, _ in
            guard let pending = controller.pendingExportRender else { return XCTFail("Missing export wait") }
            controller.receive(.renderComplete(RenderCompletePayload(
                renderID: pending.renderID, version: pending.version + 1, blockCount: 1
            )))
        }
    }

    func testRenderedPageCapturesThroughWebKitPDF() async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        controller.webView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        let result = await controller.renderForExport(change("# PDF piece\n\nBody text.\n"))
        guard case .completed = result else {
            return XCTFail("Expected an exact render completion, got \(result)")
        }

        let document = try await controller.captureExportPDF()

        XCTAssertGreaterThanOrEqual(document.pageCount, 1)
        XCTAssertFalse(document.data.isEmpty)
        XCTAssertNil(controller.pdfPieceCapture.pending)
    }

    func testDocumentCapturePreservesThePageTimeoutReason() async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        controller.webView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        let render = await controller.renderForExport(change("# Timeout"))
        guard case .completed = render else { return XCTFail("Expected a completed render") }
        controller.pdfPieceCapture.timeoutNanoseconds = 50_000_000
        controller.pdfPieceCapture.capturer = { _, _ in }
        do {
            _ = try await controller.captureExportPDF()
            XCTFail("A capture with no response must fail")
        } catch {
            XCTAssertEqual(error as? ExportPDFCaptureError, .captureFailed("timeout"))
        }
        XCTAssertNil(controller.pdfPieceCapture.pending)
    }

    func testNewerRenderSupersedesAPendingExportRender() async throws {
        try await assertPendingRenderFails(reason: "render-superseded") { controller, _ in
            _ = controller.renderForTesting(self.change("# Newer\n"))
        }
    }

    func testInvalidationResolvesAPendingExportRender() async throws {
        try await assertPendingRenderFails(reason: "invalidated") { controller, _ in
            controller.invalidate()
        }
    }

    func testCancellationResolvesAPendingExportRender() async throws {
        try await assertPendingRenderFails(reason: "cancelled") { _, task in
            task.cancel()
        }
    }

    func testWebContentTerminationResolvesAPendingExportRender() async throws {
        try await assertPendingRenderFails(reason: "web-content-process-terminated") { controller, _ in
            controller.webViewWebContentProcessDidTerminate(controller.webView)
        }
    }

    func testTimeoutResolvesAPendingExportRender() async throws {
        try await assertPendingRenderFails(reason: "timeout", timeout: 100_000_000) { _, _ in }
    }

    func testInvalidatedControllerRefusesWithoutSubmittingARender() async throws {
        let controller = try support.makeController()
        controller.invalidate()

        let result = await controller.renderForExport(change("# Never\n"))

        XCTAssertEqual(result, .failed(reason: "invalidated", renderID: -1))
        XCTAssertNil(controller.pendingExportRender)
        XCTAssertNil(controller.scrollDeliveryState.completedRenderID)
    }

    private func assertPendingRenderFails(
        reason: String,
        timeout: UInt64 = 15_000_000_000,
        trigger: @escaping @MainActor (PreviewController, Task<PreviewExportRenderResult, Never>) -> Void
    ) async throws {
        let controller = try support.makeController()
        defer { controller.invalidate() }
        controller.exportTimeoutNanoseconds = timeout
        try await support.waitUntil("preview bridge ready") { controller.isReady }
        // Swallow bridge messages so the submitted render can never complete on its own.
        _ = try await PreviewHostedTestWait.javascript(
            "window.PlainsongBridge.receive = () => {}; null",
            in: controller.webView
        )

        let task = Task { await controller.renderForExport(change("# Pending\n")) }
        if reason != "timeout" {
            try await support.waitUntil("pending export render") { controller.pendingExportRender != nil }
            trigger(controller, task)
        }

        let result = await task.value
        guard case let .failed(actualReason, renderID) = result else {
            return XCTFail("Expected \(reason), got \(result)")
        }
        XCTAssertEqual(actualReason, reason)
        XCTAssertGreaterThanOrEqual(renderID, 0)
        XCTAssertNil(controller.pendingExportRender)
    }

    private func change(_ text: String) -> DocumentTextChange {
        DocumentTextChange(text: text, version: 1, fileKind: .markdown, fileURL: nil)
    }
}
