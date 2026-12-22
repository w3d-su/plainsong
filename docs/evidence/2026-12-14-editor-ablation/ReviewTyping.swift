import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

@MainActor
extension AppBackedEditorPerformanceTests {
    func testReviewTyping() async throws {
        let counters = try XCTUnwrap(ThreadCounters())
        var initial = [UInt64](repeating: 0, count: counters.levelWordCount)
        var handled = initial
        var finished = initial
        let paragraph = "An ordinary paragraph with enough words to fill a line.\n"
        let english = String(repeating: paragraph, count: 18725)
        let chinese = String(repeating: "這是一行中文，測試文件末端輸入。\n", count: 23000)
        for scenario in ["heading", "letter", "lf", "return", "tail"] {
            let source = switch scenario {
            case "heading": "#" + english
            case "tail": chinese
            default: english
            }
            let app = try await makeAppFixture(source: source, directoryPrefix: "ReviewTyping", fileName: "sample.md")
            defer { tearDownAppFixture(app) }
            let editor = app.editor
            let view = editor.textView
            XCTAssertTrue(editor.window.makeFirstResponder(view))
            let offset = switch scenario {
            case "heading": 1
            case "tail": source.utf16.count
            default: paragraph.utf16.count * 5 + 4
            }
            let caret = NSRange(location: offset, length: 0)
            view.textSelection = caret
            view.scrollRangeToVisible(caret)
            try await Task.sleep(for: .milliseconds(350))
            await settleScheduledSwiftUIUpdate(in: editor)
            editor.window.displayIfNeeded()
            try await waitForReviewHighlight(editor, after: nil)
            let inserted = switch scenario {
            case "heading": " "
            case "tail": "字"
            case "lf": "\n"
            default: "a"
            }
            var previous: Int?
            for index in 0 ..< 26 {
                let adding = index.isMultiple(of: 2)
                previous = editor.coordinator.lastAppliedHighlightRevision
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: editor.window.windowNumber, context: nil,
                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
                ))
                let before = try XCTUnwrap(editor.coordinator.preparedDocumentTransitionGeneration)
                let didStart = counters.readLevels(into: &initial)
                let cpuStart = ExportTypingBusyMonitor.threadCPUMilliseconds()
                var handler = 0.0
                var handlerCPU = 0.0
                var didHandle = false
                let start = DispatchTime.now().uptimeNanoseconds
                let update = await measureHostedUpdate(in: editor) {
                    if !adding {
                        view.deleteBackward(nil)
                    } else if scenario == "return" {
                        view.keyDown(with: event)
                    } else {
                        view.insertText(inserted, replacementRange: .notFound)
                    }
                    handler = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    handlerCPU = ExportTypingBusyMonitor.threadCPUMilliseconds() - cpuStart
                    didHandle = counters.readLevels(into: &handled)
                }
                editor.window.displayIfNeeded()
                let display = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                let cpu = ExportTypingBusyMonitor.threadCPUMilliseconds() - cpuStart
                let didFinish = counters.readLevels(into: &finished)
                XCTAssertTrue(didStart && didHandle && didFinish)
                let updates = try XCTUnwrap(editor.coordinator.preparedDocumentTransitionGeneration) - before
                if index >= 2 {
                    let action = adding ? "insert" : "delete"
                    func work(_ from: [UInt64], _ to: [UInt64]) -> String {
                        let levels = ThreadCounters.difference(counters.levels(from: to), counters.levels(from: from))
                        return "\(levels[0].instructions + levels[1].instructions) \(levels[0].cycles) \(levels[1].cycles)"
                    }
                    print("REVIEW384 \(scenario) \(action) \(index) \(update) \(display) \(handler) \(handlerCPU) \(cpu) \(updates) \(work(initial, handled)) \(work(handled, finished))")
                }
                XCTAssertEqual(view.selectedRange(), NSRange(location: offset + (adding ? 1 : 0), length: 0))
                XCTAssertEqual(app.session.version, index + 1)
                try await Task.sleep(for: .milliseconds(80))
            }
            try await waitForReviewHighlight(editor, after: previous)
            XCTAssertTrue(app.session.text.utf8.elementsEqual(source.utf8))
        }
    }

    private func waitForReviewHighlight(_ editor: Fixture, after previous: Int?) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while editor.coordinator.lastAppliedHighlightRevision == previous, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(try XCTUnwrap(editor.coordinator.lastAppliedHighlightRevision), previous)
    }
}
