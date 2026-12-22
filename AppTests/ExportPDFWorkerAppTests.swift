import Foundation
import MarkdownCore
import PDFKit
@testable import Plainsong
@testable import PreviewKit
import XCTest
import zlib

@MainActor
final class ExportPDFWorkerAppTests: XCTestCase {
    func testDiagramExportsAndRepeatedPrintFinishWithEveryLabel() async throws {
        // Exercise the exact timeout reproducer on demand, and a smaller batch on every run.
        let count = ProcessInfo.processInfo.environment["PLAINSONG_EXPORT_MERMAID_160"] == "1" ? 160 : 3
        let source = "# Delayed diagrams\n\n" + (0 ..< count).map { index in
            "```mermaid\ngraph LR\n  A[Input \(index)] --> B[Render \(index)] --> C[Result \(index)]\n```\n\n"
        }.joined()
        let fixture = try ExportHTMLCommandAppTests().makeFixture(name: "Mermaid-\(count).md", text: source)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let state = fixture.appState
        let html = fixture.exportsDirectory.appendingPathComponent("diagrams.html")
        let pdf = fixture.exportsDirectory.appendingPathComponent("diagrams.pdf")
        let recorder = fixture.record(returning: [html, pdf])
        try await XCTUnwrap(state.exportCurrentDocumentAsHTML()).value
        try await XCTUnwrap(state.exportCurrentDocumentAsPDF()).value
        XCTAssertEqual(recorder.results.count, 2)
        for result in recorder.results {
            guard case .exported(_, 0, []) = result.result else {
                return XCTFail("Diagram export did not complete: \(result.result)")
            }
        }
        let markup = try String(contentsOf: html, encoding: .utf8)
        XCTAssertEqual(markup.components(separatedBy: "<svg").count - 1, count)
        XCTAssertFalse(markup.contains("class=\"mermaid-rendered mermaid-pending\""))
        let expected = (0 ..< count).map { String($0) }
        for label in ["Input", "Render", "Result"] {
            let pattern = try Regex(label + #"\s+(\d+)<"#)
            XCTAssertEqual(markup.matches(of: pattern).compactMap { $0[1].substring.map(String.init) }, expected)
        }
        let document = try XCTUnwrap(PDFDocument(url: pdf))
        try assertDiagramLabels(in: document, expected: expected)
        var printed: PDFDocument?
        state.exportHTMLOperations.printDocumentObserver = { printed = $0 }
        state.exportHTMLOperations.printOperationRunner = { _, _ in false }
        for _ in 0 ..< 2 {
            printed = nil
            try await XCTUnwrap(state.printCurrentDocument()).value
            XCTAssertEqual(recorder.results.last?.result, .stopped(.cancelled))
            try assertDiagramLabels(in: XCTUnwrap(printed), expected: expected)
        }
        XCTAssertEqual(fixture.session.text, source)
    }

    private func assertDiagramLabels(in document: PDFDocument, expected: [String]) throws {
        let text = try XCTUnwrap(document.string)
        for label in ["Input", "Render", "Result"] {
            let pattern = try Regex(label + #"\s*(\d+)"#)
            XCTAssertEqual(text.matches(of: pattern).compactMap { $0[1].substring.map(String.init) }, expected)
        }
    }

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

    func testLargeImageSetUsesOneTransferPerFileAndStillEnforcesBothBudgets() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAINSONG_EXPORT_IMAGE_BUDGET"] == "1")
        // Distinct paths totaling 136 MiB must fit the 256 MiB transfer budget.
        // Only the first four images fit the separate 32 MiB embed limit.
        try await exerciseImageBudget(count: 17)
        try await exerciseImageBudget(count: 33)
    }

    private func exerciseImageBudget(count: Int) async throws {
        let names = (1 ... count).map { "assets/picture-\($0).png" }
        let source = names.map { "![Picture](\($0))\n\n" }.joined()
        let fixture = try ExportHTMLCommandAppTests().makeFixture(text: source)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let png = try eightMiBImage(in: fixture.root)
        for name in names {
            try png.write(to: fixture.root.appendingPathComponent(name))
        }
        let html = fixture.exportsDirectory.appendingPathComponent("images.html")
        let pdf = fixture.exportsDirectory.appendingPathComponent("images.pdf")
        let recorder = fixture.record(returning: [html, pdf])
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsHTML()).value
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        XCTAssertEqual(recorder.results.count, 2)
        for result in recorder.results {
            if count == 33 {
                XCTAssertEqual(result.result, .stopped(.imageTransferLimit))
            } else if case .exported(_, 13, []) = result.result {
                continue
            } else {
                XCTFail("Expected four embedded images, got \(result.result)")
            }
        }
        for file in [html, pdf] {
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), count == 17)
        }
    }

    private func eightMiBImage(in root: URL) throws -> Data {
        let png = try Data(contentsOf: root.appendingPathComponent("assets/pixel.png"))
        // Add an ancillary chunk before IEND. The raster stays tiny while the
        // parent and renderer transport an actual eight MiB PNG on each read.
        let length = 8 * 1024 * 1024 - png.count - 12
        let chunk = Data("psNg".utf8) + Data(repeating: 0, count: length)
        let checksum = chunk.withUnsafeBytes {
            UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)))
        }
        var padded = Data(png.dropLast(12))
        withUnsafeBytes(of: UInt32(length).bigEndian) { padded.append(contentsOf: $0) }
        padded.append(chunk)
        withUnsafeBytes(of: checksum.bigEndian) { padded.append(contentsOf: $0) }
        padded.append(png.suffix(12))
        return padded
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

    func testCancellingWhileCoordinationIsPendingPreservesTheDestination() async throws {
        let fixture = try ExportHTMLCommandAppTests().makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let destination = fixture.exportsDirectory.appendingPathComponent("preserved.pdf")
        let original = Data("Previous PDF".utf8)
        try original.write(to: destination)
        let recorder = fixture.record(returning: [destination])
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let registry = fixture.appState.exportHTMLOperations
        registry.coordinationOverrideForTesting = ExportCoordinationPreparation {
            var iterator = hold.makeAsyncIterator()
            _ = await iterator.next()
        }
        var ready = false
        registry.didPrepareArtifact = { ready = true }
        let task = try XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF())
        let deadline = ContinuousClock.now + .seconds(15)
        while !ready, recorder.results.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(ready)
        task.cancel()
        let stop = ContinuousClock.now + .seconds(1)
        while recorder.results.isEmpty, ContinuousClock.now < stop {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(recorder.results.map(\.result), [.stopped(.cancelled)])
        XCTAssertEqual(try Data(contentsOf: destination), original)
        release.finish()
        await task.value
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

    func testDeadlineStopsTheProcessAndReportsTheOverallLimit() async throws {
        let worker = ExportPDFWorker(timeout: .milliseconds(1))
        let request = DocumentTextChange(text: "# Deadline", version: 1, fileKind: .markdown, fileURL: nil)
        do {
            _ = try await worker.capture(request, workspaceRootURL: nil, theme: "light", lineBreaks: .standard)
            XCTFail("The deadline expired before WebKit could produce an artifact")
        } catch {
            XCTAssertEqual(error as? ExportHTMLStopReason, .renderFailed(reason: "renderer-deadline"))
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
            XCTAssertEqual(error as? ExportHTMLStopReason, .renderFailed(reason: "renderer-deadline"))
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
