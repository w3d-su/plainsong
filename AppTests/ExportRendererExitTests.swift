import AppKit
import MarkdownCore
import os
@testable import Plainsong
import PreviewKit
import XCTest

final class ExportRendererExitTests: XCTestCase {
    func testOnlyRecentRepeatedEditsNearTheNextExpectedKeyArmAWait() {
        let exit = ExportRendererExit()
        let now = ContinuousClock.now
        let storage = ObjectIdentifier(self)
        XCTAssertFalse(exit.arm(at: now))
        exit.recordEdit(in: ObjectIdentifier(exit), at: now - .milliseconds(80))
        exit.recordEdit(in: storage, at: now)
        XCTAssertFalse(exit.arm(at: now + .milliseconds(60)), "Different storage")
        exit.recordEdit(in: storage, at: now + .milliseconds(250))
        XCTAssertFalse(exit.arm(at: now + .milliseconds(440)), "Slow edits")
        exit.recordEdit(in: storage, at: now + .milliseconds(400))
        XCTAssertFalse(exit.arm(at: now + .milliseconds(480)), "Next edit still 70 ms away")
        XCTAssertTrue(exit.arm(at: now + .milliseconds(500)))
    }

    func testMissedCadenceDoesNotAddAWait() {
        let exit = ExportRendererExit()
        let now = ContinuousClock.now
        exit.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(80))
        exit.recordEdit(in: ObjectIdentifier(self), at: now)
        XCTAssertFalse(exit.arm(at: now + .milliseconds(140)))
        XCTAssertFalse(exit.arm(at: now + .milliseconds(200)))
    }

    func testSteadyTypingReleasesExitAfterAnEditAcrossTheWholeCycle() {
        let start = ContinuousClock.now
        let storage = ObjectIdentifier(self)
        for period in [60, 80, 125, 200] {
            for offset in 0 ..< period {
                let exit = ExportRendererExit()
                exit.recordEdit(in: storage, at: start - .milliseconds(period))
                exit.recordEdit(in: storage, at: start)
                let waiting = exit.arm(at: start + .milliseconds(offset))
                if waiting {
                    XCTAssertGreaterThanOrEqual(offset, 16)
                    XCTAssertLessThanOrEqual(period - offset, 50)
                    exit.recordEdit(in: storage, at: start + .milliseconds(period))
                    XCTAssertEqual(exit.waitForEdit(), .success)
                } else {
                    XCTAssertGreaterThan(period - offset, 40)
                }
            }
        }
    }

    func testOneActionWithSeveralNotificationsDoesNotPredictAnotherKey() {
        let now = ContinuousClock.now
        let storage = ObjectIdentifier(self)
        for gap in [0, 5, 15, 16] {
            let exit = ExportRendererExit()
            exit.recordEdit(in: storage, at: now - .milliseconds(gap))
            exit.recordEdit(in: storage, at: now)
            XCTAssertEqual(exit.arm(at: now + .milliseconds(30)), gap == 16)
        }
    }

    func testExtraTransactionsKeepThePreviousTypingInterval() {
        let exit = ExportRendererExit()
        let now = ContinuousClock.now
        let storage = ObjectIdentifier(self)
        exit.recordEdit(in: storage, at: now - .milliseconds(125))
        exit.recordEdit(in: storage, at: now)
        exit.recordEdit(in: storage, at: now + .milliseconds(5))
        XCTAssertFalse(exit.arm(at: now + .milliseconds(35)))
        XCTAssertTrue(exit.arm(at: now + .milliseconds(130)))
    }

    @MainActor
    func testCharacterEditReleasesExitButAttributeChangeDoesNotArmIt() {
        let storage = NSTextStorage(string: "a")
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let exit = ExportRendererExit(now: { clock.withLock { $0 } })
        let observer = exit.observeEdits()
        defer { NotificationCenter.default.removeObserver(observer) }
        storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "z")
        clock.withLock { $0 = start + .milliseconds(60) }
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 1))
        XCTAssertFalse(exit.arm(at: start + .milliseconds(100)))
        storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "b")
        XCTAssertTrue(exit.arm(at: start + .milliseconds(100)))
        clock.withLock { $0 = start + .milliseconds(120) }
        storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "c")
        XCTAssertEqual(exit.waitForEdit(), .success)
        XCTAssertFalse(exit.arm(at: start + .milliseconds(160)))
    }

    func testCancellationBeforeAndAfterArmingCannotLoseAWakeup() {
        let before = ExportRendererExit()
        let now = ContinuousClock.now
        before.cancel()
        before.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(120))
        before.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(60))
        XCTAssertFalse(before.arm(at: now))

        let during = ExportRendererExit()
        during.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(76))
        during.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(16))
        XCTAssertTrue(during.arm(at: now))
        during.cancel()
        during.cancel()
        XCTAssertEqual(during.waitForEdit(), .success)
    }

    func testPauseInTypingDoesNotRequireAnotherEdit() {
        let exit = ExportRendererExit()
        let now = ContinuousClock.now
        exit.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(399))
        exit.recordEdit(in: ObjectIdentifier(self), at: now - .milliseconds(199))
        XCTAssertTrue(exit.arm(at: now))
        XCTAssertEqual(exit.waitForEdit(), .timedOut)
    }

    func testLateEditsAndStopsAfterTimeoutLeaveNoPendingSignal() {
        let exit = ExportRendererExit(wait: { $0.wait(timeout: .now()) })
        let now = ContinuousClock.now
        let storage = ObjectIdentifier(self)
        exit.recordEdit(in: storage, at: now - .milliseconds(80))
        exit.recordEdit(in: storage, at: now)
        XCTAssertTrue(exit.arm(at: now + .milliseconds(60)))
        exit.recordEdit(in: ObjectIdentifier(exit), at: now + .milliseconds(65))
        XCTAssertEqual(exit.waitForEdit(), .timedOut, "An unrelated text field must not wake the worker")
        exit.recordEdit(in: storage, at: now + .milliseconds(180))
        exit.cancel()
        XCTAssertEqual(exit.waitForEdit(), .timedOut)
    }

    private var request: ExportPDFRequest {
        ExportPDFRequest(
            output: .pdf, text: "# EOF", version: 3, fileKind: .markdown, fileURL: nil,
            assets: PreviewController.exportAssetContext(fileURL: nil, workspaceRootURL: nil),
            theme: "light", lineBreaks: .standard
        )
    }

    private var data: Data {
        Data("%PDF-1.7\n%%EOF\n".utf8)
    }

    private func renderer(status: Int) throws -> Process {
        let reply = Pipe()
        let channel = ExportPDFTransport(input: reply.fileHandleForReading, output: reply.fileHandleForWriting)
        let artifact = ExportRenderArtifact(data: data, omittedImageCount: 0, shrunkPages: [], timing: nil)
        try channel.sendArtifact(artifact, for: request.output, version: request.version)
        try channel.output.close()
        let encoded = try XCTUnwrap(channel.input.readToEnd()).base64EncodedString()
        // Close stdout first. stdin must reach EOF before this renderer can exit.
        let renderer = Process()
        renderer.executableURL = URL(fileURLWithPath: "/bin/sh")
        renderer.arguments = [
            "-c", #"printf %s "$1" | /usr/bin/base64 -D || exit 1; exec 1>&-; /bin/cat >/dev/null; exit "$2""#,
            "fixture", encoded, String(status),
        ]
        return renderer
    }

    func testHostReleasesTheChildAfterEOFAndStillChecksItsExitStatus() throws {
        for status in [0, 17] {
            let renderer = try renderer(status: status)
            let worker = ExportPDFWorker(timeout: .seconds(3))
            if status == 0 {
                XCTAssertEqual(try worker.run(request, with: renderer).data, data)
            } else {
                XCTAssertThrowsError(try worker.run(request, with: renderer)) {
                    XCTAssertEqual($0 as? ExportHTMLStopReason, .renderFailed(reason: "renderer-exited(status=17)"))
                }
            }
            XCTAssertFalse(worker.isRunning)
        }
    }

    @MainActor
    func testArmedWorkerClosesInputOnlyAfterNextEdit() throws {
        try exerciseArmedWorker(cancel: false)
    }

    @MainActor
    func testStopReleasesTheArmedWorkerAndRejectsTheArtifact() throws {
        try exerciseArmedWorker(cancel: true)
    }

    @MainActor
    private func exerciseArmedWorker(cancel: Bool) throws {
        let entered = DispatchSemaphore(value: 0)
        let now = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: now)
        let exit = ExportRendererExit(now: { clock.withLock { $0 } }) { semaphore in
            entered.signal()
            // This is a deadlock guard. Assert an actual signal instead of a duration.
            let result = semaphore.wait(timeout: .now() + .seconds(10))
            XCTAssertEqual(result, .success)
            return result
        }
        let child = try renderer(status: 0)
        let storage = NSTextStorage(string: "a")
        let observer = exit.observeEdits()
        defer { NotificationCenter.default.removeObserver(observer) }
        let range = NSRange(location: 0, length: 1)
        storage.replaceCharacters(in: range, with: "b")
        clock.withLock { $0 = now + .milliseconds(80) }
        storage.replaceCharacters(in: range, with: "c")
        clock.withLock { $0 = now + .milliseconds(140) }
        let worker = ExportPDFWorker(timeout: .seconds(15), rendererExit: exit)
        let request = request
        let outcome = OSAllocatedUnfairLock<Result<ExportRenderArtifact, Error>?>(initialState: nil)
        let run = DispatchWorkItem { @Sendable in
            let result = Result { try worker.run(request, with: child) }
            outcome.withLock { $0 = result }
        }
        DispatchQueue(label: "app.plainsong.tests.armed-worker", qos: .userInitiated).async(execute: run)
        defer { if worker.isRunning { worker.stopForTermination() } }
        guard entered.wait(timeout: .now() + .seconds(10)) == .success else {
            return XCTFail("Worker skipped the edit wait")
        }
        XCTAssertTrue(worker.isRunning)
        // This fixture drains stdin through cat. A successful write proves the
        // host has not closed it before the wakeup.
        let pipe = try XCTUnwrap(child.standardInput as? Pipe)
        try pipe.fileHandleForWriting.write(contentsOf: Data([0]))
        if cancel {
            worker.stop(.documentChanged)
        } else {
            clock.withLock { $0 = now + .milliseconds(160) }
            storage.replaceCharacters(in: range, with: "d")
        }
        XCTAssertEqual(run.wait(timeout: .now() + .seconds(10)), .success)
        let result = try XCTUnwrap(outcome.withLock { $0 })
        if cancel {
            XCTAssertThrowsError(try result.get()) {
                XCTAssertEqual($0 as? ExportHTMLStopReason, .documentChanged)
            }
            XCTAssertEqual(worker.stopReason, .documentChanged)
        } else {
            XCTAssertEqual(try result.get().data, data)
            XCTAssertEqual(child.terminationStatus, 0)
        }
        XCTAssertFalse(worker.isRunning)
    }
}
