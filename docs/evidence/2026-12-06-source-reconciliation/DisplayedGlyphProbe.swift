import AppKit
import CoreMedia
import CoreVideo
@testable import EditorKit
@preconcurrency import ScreenCaptureKit
import XCTest

private struct GlyphFrame {
    let time: UInt64
    let brightness: [UInt8]
}

private final class GlyphObserver: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var history: [GlyphFrame] = []

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? NSNumber)?.intValue == SCFrameStatus.complete.rawValue,
              let time = info[.displayTime] as? NSNumber,
              let image = sampleBuffer.imageBuffer,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess
        else { return }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let memory = CVPixelBufferGetBaseAddress(image) else { return }
        let bytes = memory.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(image)
        var brightness: [UInt8] = []
        for row in 0 ..< CVPixelBufferGetHeight(image) {
            let start = row * CVPixelBufferGetBytesPerRow(image)
            for column in 0 ..< width {
                brightness.append(bytes[start + 4 * column + 1])
            }
        }
        let frame = GlyphFrame(time: time.uint64Value, brightness: brightness)
        lock.withLock {
            history.append(frame)
            if history.count > 80 { history.removeFirst() }
        }
    }

    func frames() -> [GlyphFrame] {
        lock.withLock { history }
    }
}

@MainActor
extension AppBackedEditorPerformanceTests {
    func testFirstDisplayedGlyphAfterKeyEvent() async throws {
        try XCTSkipUnless(CGPreflightScreenCaptureAccess(), "Capture permission is unavailable to the test host")
        let prefix = "12345 "
        let source = try prefix + "\n" + Self.fixtureText("Fixtures/large-1mb.md")
        let app = try await makeAppFixture(source: source, directoryPrefix: "DisplayedGlyph", fileName: "doc.md")
        defer { tearDownAppFixture(app) }
        let editor = app.editor
        let window = editor.window
        window.center()
        let screen = try XCTUnwrap(window.screen)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        editor.textView.textSelection = NSRange(location: prefix.utf16.count, length: 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        let caret = editor.textView.firstRect(forCharacterRange: editor.textView.textSelection, actualRange: nil)
        let area = CGRect(x: floor(caret.minX - screen.frame.minX), y: floor(screen.frame.maxY - caret.maxY),
                          width: 24, height: ceil(caret.height))
        XCTAssertGreaterThan(area.height, 4)
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let displayID = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        let display = try XCTUnwrap(content.displays.first { $0.displayID == displayID.uint32Value })
        let target = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(window.windowNumber) })
        let region = area.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
        let higher = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, target.windowID)
            as? [[String: Any]])
        let occluded = higher.contains { info in
            guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0 > 0 else { return false }
            return rect.intersects(region)
        }
        try XCTSkipIf(occluded, "The test glyph region is covered by another window")
        print("GLYPH_DISPLAY \(screen.maximumFramesPerSecond) Hz, scale \(screen.backingScaleFactor)")
        let filter = SCContentFilter(display: display, including: [target])
        let config = SCStreamConfiguration()
        config.sourceRect = area
        config.width = Int(area.width * screen.backingScaleFactor)
        config.height = Int(area.height * screen.backingScaleFactor)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(60, screen.maximumFramesPerSecond)))
        let observer = GlyphObserver()
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(observer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "DisplayedGlyph"))
        try await stream.startCapture()
        do {
            try await measureGlyph(editor: editor, observer: observer, prefix: prefix)
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
    }

    private func measureGlyph(editor: Fixture, observer: GlyphObserver, prefix: String) async throws {
        func pressKey() throws -> UInt64 {
            try XCTSkipUnless(editor.window.isKeyWindow && NSApp.isActive, "The test editor does not have key focus")
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: editor.window.windowNumber, context: nil,
                                                       characters: "w", charactersIgnoringModifiers: "w",
                                                       isARepeat: false, keyCode: 13))
            let begin = mach_absolute_time()
            editor.window.sendEvent(event)
            return begin
        }
        func pause() async throws {
            try await Task.sleep(nanoseconds: 180_000_000)
        }
        try await pause()
        let empty = try XCTUnwrap(observer.frames().last)
        let calibration = try pressKey()
        try await pause()
        XCTAssertEqual(editor.textView.text?.hasPrefix(prefix + "w\n"), true)
        let ink = try XCTUnwrap(observer.frames().last { $0.time >= calibration })
        let mask = empty.brightness.indices.filter { abs(Int(ink.brightness[$0]) - Int(empty.brightness[$0])) >= 35 }
        print("GLYPH_CALIBRATION \(mask.count)")
        XCTAssertGreaterThanOrEqual(mask.count, 12)
        guard mask.count >= 12 else { return }
        func resembles(_ frame: GlyphFrame, _ reference: GlyphFrame) -> Bool {
            mask.filter { abs(Int(frame.brightness[$0]) - Int(reference.brightness[$0])) < 25 }.count * 5 >= mask
                .count * 4
        }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        for sample in 0 ..< 10 {
            editor.textView.deleteBackward(nil)
            try await pause()
            XCTAssertEqual(editor.textView.text?.hasPrefix(prefix + "\n"), true)
            let cleared = try XCTUnwrap(observer.frames().last)
            XCTAssertTrue(resembles(cleared, empty))
            let begin = try pressKey()
            try await pause()
            XCTAssertEqual(editor.textView.text?.hasPrefix(prefix + "w\n"), true)
            let displayed = try XCTUnwrap(observer.frames().first { $0.time >= begin && resembles($0, ink) })
            let elapsed = Double(displayed.time - begin) * Double(timebase.numer) / Double(timebase.denom)
            print("DISPLAYED_GLYPH_NS \(sample) \(Int(elapsed))")
        }
    }
}
