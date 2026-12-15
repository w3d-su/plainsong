import Foundation
import MarkdownCore
import PDFKit
@testable import Plainsong
@testable import PreviewKit
import XCTest

@MainActor
final class ExportPDFWorkerAppTests: XCTestCase {
    func testCommandCapturesTheExactRevisionWithLocalImagesAndNoHostWebView() async throws {
        let source = "# Worker heading\n\n![local](assets/pixel.png)\n\n![missing](assets/absent.png)\n"
        let fixture = try ExportHTMLCommandAppTests().makeFixture(text: source)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let destination = fixture.exportsDirectory.appendingPathComponent("isolated.pdf")
        let state = fixture.appState
        let recorder = fixture.record(returning: [destination])
        var timings: [PreviewRenderTiming] = []
        state.exportHTMLOperations.didInspectDestination = { [weak state] in
            XCTAssertNil(state?.exportHTMLOperations.pdfWorker)
            XCTAssertNil(state?.exportHTMLOperations.offscreenController)
        }
        state.exportHTMLOperations.pdfRenderTimingObserver = { timings.append($0) }
        try await XCTUnwrap(state.exportCurrentDocumentAsPDF()).value
        guard case .exported(_, 1, []) = recorder.results.first?.result else {
            return XCTFail("Expected precisely one missing image, got \(recorder.results)")
        }
        XCTAssertEqual(timings.map(\.version), [fixture.session.version])
        XCTAssertTrue(recorder.controllers.isEmpty)
        XCTAssertNil(state.exportHTMLOperations.pdfWorker)
        let document = try XCTUnwrap(PDFDocument(url: destination))
        XCTAssertTrue(try XCTUnwrap(document.string).contains("Worker heading"))
        XCTAssertEqual(fixture.session.text, source)
    }

    func testFollowingHTMLUsesANewWorkerAndMatchesTheInProcessReference() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture(
            text: "# Shared snapshot\n\n![local](assets/pixel.png)\n\n![missing](absent.png)\n\n臺灣"
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let state = fixture.appState
        let pdf = fixture.exportsDirectory.appendingPathComponent("first.pdf")
        let html = fixture.exportsDirectory.appendingPathComponent("second.html")
        let reference = fixture.exportsDirectory.appendingPathComponent("reference.html")
        let recorder = fixture.record(returning: [pdf, html, reference])
        var timings: [PreviewRenderTiming] = []
        state.exportHTMLOperations.pdfRenderTimingObserver = { timings.append($0) }
        try await XCTUnwrap(state.exportCurrentDocumentAsPDF()).value
        try await XCTUnwrap(state.exportCurrentDocumentAsHTML()).value
        XCTAssertEqual(timings.map(\.version), Array(repeating: fixture.session.version, count: 2))
        XCTAssertTrue(recorder.controllers.isEmpty)
        XCTAssertNil(state.exportHTMLOperations.pdfWorker)
        state.exportHTMLOperations.inspectHTMLControllerInProcess = true
        try await XCTUnwrap(state.exportCurrentDocumentAsHTML()).value
        XCTAssertTrue(try XCTUnwrap(recorder.controllers.first).isInvalidated)
        XCTAssertEqual(try Data(contentsOf: html), try Data(contentsOf: reference))
        XCTAssertEqual(recorder.results.count, 3)
        for result in recorder.results {
            guard case .exported(_, 1, []) = result.result else { return XCTFail("Expected one omitted image") }
        }
    }

    func testInvalidMDXAndCancelledPanelCannotReplaceADestination() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture(
            name: "broken.mdx",
            text: "# Broken\n\n<Component unclosed\n"
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let destination = fixture.exportsDirectory.appendingPathComponent("invalid.pdf")
        let original = Data("Original".utf8)
        try original.write(to: destination)
        let recorder = fixture.record(returning: [nil, destination])
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        XCTAssertEqual(
            recorder.results.map(\.result),
            [.stopped(.cancelled), .stopped(.renderFailed(reason: "mdx-stale-or-error"))]
        )
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func testCancellationAndWorkspaceChangeWhileRenderingWriteNothing() async throws {
        for cancel in [true, false] {
            let fixture = try ExportHTMLCommandAppTests().makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let state = fixture.appState
            let destination = fixture.exportsDirectory.appendingPathComponent("cancelled.pdf")
            let recorder = fixture.record(returning: [destination])
            let task = try XCTUnwrap(state.exportCurrentDocumentAsPDF())
            try await waitForWorker(state)
            if cancel {
                state.cancelExportHTML()
            } else {
                state.workspaceRootURL = nil
            }
            await task.value
            XCTAssertEqual(recorder.results.map(\.result), [.stopped(cancel ? .cancelled : .workspaceChanged)])
            XCTAssertNil(state.exportHTMLOperations.pdfWorker)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testSupersedingAWorkerDoesNotCancelItsReplacement() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let earlier = fixture.exportsDirectory.appendingPathComponent("earlier.pdf")
        let later = fixture.exportsDirectory.appendingPathComponent("later.pdf")
        let state = fixture.appState
        let recorder = fixture.record(returning: [earlier, later])
        let first = try XCTUnwrap(state.exportCurrentDocumentAsPDF())
        try await waitForWorker(state)
        let second = try XCTUnwrap(state.exportCurrentDocumentAsPDF())
        await first.value
        await second.value
        XCTAssertEqual(recorder.results.count, 2)
        XCTAssertTrue(recorder.results.contains { $0.result == .stopped(.superseded) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: earlier.path))
        XCTAssertNotNil(PDFDocument(url: later))
    }

    func testEditAfterWorkerReturnsPreservesExistingPDF() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let destination = fixture.exportsDirectory.appendingPathComponent("preserved.pdf")
        let original = Data("Previous PDF".utf8)
        try original.write(to: destination)
        let recorder = fixture.record(returning: [destination])
        fixture.appState.exportHTMLOperations.didPrepareArtifact = { [session = fixture.session] in
            session.replaceText("# Edited")
        }
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        XCTAssertEqual(recorder.results.map(\.result), [.stopped(.documentChanged)])
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func testNestedDocumentUsesItsOwnBaseDirectoryAndRejectsAnEscapingLink() async throws {
        let source = "# Nested\n\n![inside](pixel.png)\n\n![escape](outside.png)\n"
        let fixture = try ExportHTMLCommandAppTests().makeFixture(name: "assets/article.md", text: source)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let outside = fixture.root.deletingLastPathComponent().appendingPathComponent("\(UUID()).png")
        try FileManager.default.copyItem(at: fixture.root.appendingPathComponent("assets/pixel.png"), to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("assets/outside.png"), withDestinationURL: outside
        )
        let destination = fixture.exportsDirectory.appendingPathComponent("nested.pdf")
        let recorder = fixture.record(returning: [destination])
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        guard case .exported(_, 1, []) = recorder.results.first?.result else {
            return XCTFail("Expected only the contained image, got \(recorder.results)")
        }
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: destination)?.string).contains("Nested"))
    }

    func testHostRejectsOutsideAndSymlinkedAssets() throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let image = fixture.root.appendingPathComponent("assets/pixel.png")
        let link = fixture.exportsDirectory.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
        let access = try XCTUnwrap(PreviewController.exportAssetContext(
            fileURL: fixture.exportsDirectory.appendingPathComponent("document.md"), workspaceRootURL: nil
        ).makeExportAccess())
        XCTAssertThrowsError(try PreviewController.exportAsset(at: image, within: access))
        XCTAssertThrowsError(try PreviewController.exportAsset(at: link, within: access))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/remote.png"))
        XCTAssertThrowsError(try PreviewController.exportAsset(at: remote, within: access))
    }

    func testIncompleteFrameCannotBecomeAnArtifact() throws {
        let pipe = Pipe()
        let channel = ExportPDFTransport(input: pipe.fileHandleForReading, output: pipe.fileHandleForWriting)
        try channel.output.write(contentsOf: Data([0, 0, 0, 0, 0, 0, 0, 48, 1, 2, 3]))
        try channel.output.close()
        XCTAssertThrowsError(try channel.receive(ExportPDFMessage.self))
    }

    func testDeadlineStopsTheProcessAndReportsTimeout() async throws {
        let worker = ExportPDFWorker(timeout: .milliseconds(1))
        let request = DocumentTextChange(text: "# Deadline", version: 1, fileKind: .markdown, fileURL: nil)
        do {
            _ = try await worker.capture(request, workspaceRootURL: nil, theme: "light", lineBreaks: .standard)
            XCTFail("The deadline expired before WebKit could produce an artifact")
        } catch {
            XCTAssertEqual(error as? ExportHTMLStopReason, .renderFailed(reason: "timeout"))
        }
        XCTAssertFalse(worker.isRunning)
    }

    func testEditingDirtySourceStopsRendererBeforePublication() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let state = fixture.appState
        fixture.session.replaceText("# Dirty")
        let destination = fixture.exportsDirectory.appendingPathComponent("edited.pdf")
        let original = Data("Previous PDF".utf8)
        try original.write(to: destination)
        let recorder = fixture.record(returning: [destination])
        let task = try XCTUnwrap(state.exportCurrentDocumentAsPDF())
        try await waitForWorker(state)
        let worker = try XCTUnwrap(state.exportHTMLOperations.pdfWorker)
        fixture.session.replaceText("# Newer revision")
        await task.value
        XCTAssertEqual(worker.stopReason, .documentChanged)
        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(recorder.results.map(\.result), [.stopped(.documentChanged)])
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func testDeadlineEscalatesWhenRendererDoesNotExitGracefully() async {
        let worker = ExportPDFWorker(timeout: .milliseconds(20)) { process in
            // Simulate a helper that never responds to the graceful stop.
            XCTAssertEqual(kill(process.processIdentifier, SIGSTOP), 0)
        }
        let request = DocumentTextChange(text: "# Stalled", version: 1, fileKind: .markdown, fileURL: nil)
        let start = ContinuousClock.now
        do {
            _ = try await worker.capture(request, workspaceRootURL: nil, theme: "light", lineBreaks: .standard)
            XCTFail("A stalled renderer returned an artifact")
        } catch {
            XCTAssertEqual(error as? ExportHTMLStopReason, .renderFailed(reason: "timeout"))
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(500))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertFalse(worker.isRunning)
    }

    func testConfirmedQuitCancelsAllRegisteredWindowExports() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let state = fixture.appState
        let sibling = state.makeSiblingFacade(admitsFileOperations: true)
        sibling.shownSession = fixture.session
        sibling.exportHTMLOperations.activeTask = Task { try? await Task.sleep(for: .seconds(10)) }
        let destination = fixture.exportsDirectory.appendingPathComponent("quit.pdf")
        let recorder = fixture.record(returning: [destination])
        let task = try XCTUnwrap(state.exportCurrentDocumentAsPDF())
        try await waitForWorker(state)
        let worker = try XCTUnwrap(state.exportHTMLOperations.pdfWorker)
        state.stopExportsForTermination()
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(sibling.exportHTMLOperations.activeTask?.isCancelled, true)
        await task.value
        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(recorder.results.map(\.result), [.stopped(.cancelled)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testIdleRendererSurvivesParentCheckAndExitsOnClosedInput() async throws {
        let child = Process()
        child.executableURL = try XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "PlainsongPDFRenderer"))
        child.environment = ["HOME": NSHomeDirectory(), "CFFIXED_USER_HOME": NSHomeDirectory(),
                             "TMPDIR": NSTemporaryDirectory()]
        let input = Pipe()
        child.standardInput = input
        child.standardOutput = Pipe()
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        // Keep the channel blocked beyond the first parent-liveness callback.
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertTrue(child.isRunning)
        try input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(5)
        while child.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(child.isRunning)
        if !child.isRunning {
            XCTAssertEqual(child.terminationReason, .exit)
            XCTAssertEqual(child.terminationStatus, EXIT_FAILURE)
        }
    }

    func testRegistryTeardownCancelsItsTask() {
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        var registry: ExportHTMLOperationRegistry? = ExportHTMLOperationRegistry()
        registry?.activeTask = task
        registry = nil
        XCTAssertTrue(task.isCancelled)
    }

    private func waitForWorker(_ state: AppState) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while state.exportHTMLOperations.pdfWorker?.isRunning != true,
              state.exportHTMLOperations.activeOperationID != nil, ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(state.exportHTMLOperations.pdfWorker?.isRunning, true)
        XCTAssertNil(state.exportHTMLOperations.offscreenController)
    }
}
