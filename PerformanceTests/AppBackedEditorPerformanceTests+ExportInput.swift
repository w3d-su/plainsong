import AppKit
@testable import EditorKit
@testable import Plainsong
import PreviewKit
import XCTest

@MainActor
extension AppBackedEditorPerformanceTests {
    private final class ExportInputPhases {
        var inspected: ContinuousClock.Instant?
        var render: PreviewRenderTiming?
        var prepared: ContinuousClock.Instant?
    }

    func testReturnAndBackspaceDuringExport() async throws {
        guard ProcessInfo.processInfo.environment["PLAINSONG_EXPORT_INPUT"] == "1" else {
            throw XCTSkip("Opt in with TEST_RUNNER_PLAINSONG_EXPORT_INPUT=1")
        }
        let source = try Self.fixtureText("Fixtures/large-1mb.md")
        let paragraph = "An ordinary paragraph with enough words to fill a line.\n"
        let english = String(repeating: paragraph, count: 18725)
        let editing = try await makeAppFixture(source: english, directoryPrefix: "ExportInput", fileName: "input.md")
        defer { tearDownAppFixture(editing) }
        let editor = editing.editor
        let offset = paragraph.utf16.count * 5 + 4
        XCTAssertTrue(editor.window.makeFirstResponder(editor.textView))
        editor.textView.textSelection = NSRange(location: offset, length: 0)
        editor.textView.scrollRangeToVisible(editor.textView.selectedRange())
        try await pauseBetweenExportTypingArms(in: editing)
        editor.window.displayIfNeeded()
        print("EXPORT_INPUT load \(Self.oneMinuteLoad()) \(source.utf8.count) \(english.utf8.count)")
        try await typeReturnPairs(in: editing, label: "idle", start: .now, offset: offset)
        let end = try XCTUnwrap(source.range(of: "## Section 00161"))
        let pdfFirst = ProcessInfo.processInfo.environment["PLAINSONG_EXPORT_PDF_FIRST"] == "1"
        let products: [ExportCommandProduct] = pdfFirst ? [.pdf, .html] : [.html, .pdf]
        for product in products {
            let document = product == .html ? source : String(source[..<end.lowerBound])
            let exporting = try await makeAppFixture(
                source: document, directoryPrefix: "ExportInput", fileName: "export.md"
            )
            defer { tearDownAppFixture(exporting) }
            exporting.appState.exportHTMLOperations
                .panelWindowProvider = { [window = exporting.editor.window] in window }
            editor.window.makeKeyAndOrderFront(nil)
            XCTAssertTrue(editor.window.makeFirstResponder(editor.textView))
            let label = product.pathExtension
            print("EXPORT_INPUT source \(label) \(document.utf8.count)")
            if product == .html {
                try await recordExportInputWindow(.html, label: "cold", exporting: exporting)
            }
            try await recordExportInputWindow(product, label: label, exporting: exporting)
            try await recordExportInputWindow(product, label: "\(label)-keys", exporting: exporting) { start, box in
                try await self.typeReturnPairs(in: editing, label: label, start: start, offset: offset, box: box)
            }
            XCTAssertTrue(editing.session.text.utf8.elementsEqual(english.utf8))
            XCTAssertTrue(exporting.session.text.utf8.elementsEqual(document.utf8))
        }
    }

    private func recordExportInputWindow(
        _ product: ExportCommandProduct,
        label: String,
        exporting: AppFixture,
        typing: (@MainActor (ContinuousClock.Instant, ExportTypingResultBox) async throws -> Void)? = nil
    ) async throws {
        try await pauseBetweenExportTypingArms(in: exporting)
        let state = exporting.appState
        let phases = ExportInputPhases()
        state.exportHTMLOperations.didInspectDestination = { [weak state] in
            phases.inspected = .now
            let controller = state?.exportHTMLOperations.offscreenController
            controller?.renderTimingObserver = { phases.render = $0 }
        }
        state.exportHTMLOperations.didPrepareArtifact = { phases.prepared = .now }
        let destination = exporting.rootURL.appendingPathComponent("\(label).\(product.pathExtension)")
        let monitor = ExportTypingBusyMonitor()
        monitor.start()
        let uptime = ProcessInfo.processInfo.systemUptime
        let start = ContinuousClock.now
        let operation = try await startExportTypingOperation(product, to: destination, in: exporting)
        try await typing?(start, operation.box)
        await operation.task.value
        let slices = monitor.stop()
        guard case let .exported(_, omissions, _) = operation.box.result else {
            throw ExportTypingProbeError(message: "\(label) ended \(String(describing: operation.box.result))")
        }
        let finished = try Self.exportTypingMilliseconds(XCTUnwrap(operation.box.finishedAt) - start)
        XCTAssertEqual(omissions, product == .html ? 1274 : 160)
        if typing != nil {
            XCTAssertGreaterThan(finished, 120, "No Backspace deadline during export")
        }
        let inspected = try Self.exportTypingMilliseconds(XCTUnwrap(phases.inspected) - start)
        let prepared = try Self.exportTypingMilliseconds(XCTUnwrap(phases.prepared) - start)
        let render = try XCTUnwrap(phases.render)
        let sent = (render.sentUptime - uptime) * 1000
        let rendered = (render.completedUptime - uptime) * 1000
        let cpu = slices.reduce(0.0) { $0 + $1.cpuMilliseconds }
        let bytes = try Data(contentsOf: destination, options: .mappedIfSafe).count
        XCTAssertGreaterThan(bytes, 0)
        try FileManager.default.removeItem(at: destination)
        print("EXPORT_INPUT export \(label) \(inspected) \(sent) \(rendered) \(prepared) \(finished) \(cpu) " +
            "\(omissions) \(bytes) \(Self.oneMinuteLoad())")
        for slice in slices where slice.wallMilliseconds >= 2 && slice.startMilliseconds < finished {
            print("EXPORT_INPUT slice \(label) \(slice.startMilliseconds) \(slice.wallMilliseconds) " +
                "\(slice.cpuMilliseconds)")
        }
    }

    private func typeReturnPairs(
        in app: AppFixture, label: String, start: ContinuousClock.Instant, offset: Int,
        box: ExportTypingResultBox? = nil
    ) async throws {
        let editor = app.editor
        let view = editor.textView
        let version = app.session.version
        for position in 0 ..< Self.exportTypingMaximumKeystrokes {
            let scheduled = start + .milliseconds(40 + 80 * position)
            let adding = position.isMultiple(of: 2)
            if adding, position >= 32, box == nil || box?.finishedAt.map({ $0 < scheduled }) == true { return }
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: editor.window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36
            ))
            try await Task.sleep(until: scheduled, tolerance: .zero, clock: .continuous)
            let began = ContinuousClock.now
            let cpuStart = ExportTypingBusyMonitor.threadCPUMilliseconds()
            var handler = 0.0
            var handlerCPU = 0.0
            let update = await measureHostedUpdate(in: editor) {
                if adding {
                    view.keyDown(with: event)
                } else {
                    view.deleteBackward(nil)
                }
                handler = Self.exportTypingMilliseconds(.now - began)
                handlerCPU = ExportTypingBusyMonitor.threadCPUMilliseconds() - cpuStart
            }
            editor.window.displayIfNeeded()
            let display = Self.exportTypingMilliseconds(.now - began)
            let cpu = ExportTypingBusyMonitor.threadCPUMilliseconds() - cpuStart
            let delay = Self.exportTypingMilliseconds(began - scheduled)
            print("EXPORT_INPUT key \(label) \(position) \(delay) \(handler) \(handlerCPU) \(update) \(display) \(cpu)")
            XCTAssertEqual(view.selectedRange(), NSRange(location: offset + (adding ? 1 : 0), length: 0))
            XCTAssertEqual(app.session.version, version + position + 1)
            cancelScheduledAppWork(in: app.appState)
        }
        XCTFail("The export outlasted the input schedule")
    }
}
