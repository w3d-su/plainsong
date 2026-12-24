
// Temporary test-only fixture. AppKit can start the XCTest host in the background.
@MainActor
private final class CompletionTimingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor
extension AppBackedEditorPerformanceTests {
    func testClosingColonWithVisibleSuggestions() async throws {
        let large = try Self.fixtureText("Fixtures/large-1mb.md")
        XCTAssertGreaterThanOrEqual(large.utf8.count, 1_048_576)
        try await probeCompletionColon(prefix: ":smile", suffix: "\n" + large, name: "emoji")
        try await probeCompletionColon(prefix: "---\ntitle", suffix: "\n---\n" + large, name: "yaml")
    }

    private func probeCompletionColon(prefix: String, suffix: String, name: String) async throws {
        let app = try await makeAppFixture(
            source: prefix + suffix, directoryPrefix: "ColonProbe", fileName: "post.md"
        )
        defer { tearDownAppFixture(app) }
        let editor = app.editor
        let view = editor.textView
        XCTAssertTrue(editor.window.makeFirstResponder(view))
        view.textSelection = NSRange(location: prefix.utf16.count, length: 0)
        try await Task.sleep(for: .milliseconds(150))
        await settleScheduledSwiftUIUpdate(in: editor)
        XCTAssertTrue(editor.window.firstResponder === view)
        XCTAssertEqual(view.selectedRange(), NSRange(location: prefix.utf16.count, length: 0))
        // Dispatch the shortcut through STTextView to keep the test from inlining either implementation.
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: editor.window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        ))
        XCTAssertTrue(view.performKeyEquivalent(with: shortcut))
        // The attached child inherits the parent window level. Identify it by class and visibility.
        func popupIsVisible() -> Bool {
            editor.window.childWindows?.contains {
                $0.isVisible && NSStringFromClass(type(of: $0)).hasSuffix("STCompletionWindow")
            } == true
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !popupIsVisible(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard popupIsVisible() else { XCTFail("Missing initial suggestions for \(name)"); return }
        let recent = editor.coordinator.recentCompletionIDs
        var handler = 0.0
        let total = await measureHostedUpdate(in: editor) {
            let start = DispatchTime.now().uptimeNanoseconds
            view.insertText(":", replacementRange: .notFound)
            handler = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        let atLayout = popupIsVisible()
        XCTAssertTrue(app.session.text.utf8.elementsEqual((prefix + ":" + suffix).utf8))
        try await Task.sleep(for: .milliseconds(100))
        let afterDelay = popupIsVisible()
        let enter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: editor.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        NSApp.sendEvent(enter)
        await settleScheduledSwiftUIUpdate(in: editor)
        let preserved = app.session.text.utf8.elementsEqual((prefix + ":\n" + suffix).utf8)
        let heart = app.session.text.utf8.elementsEqual((prefix + "❤️" + suffix).utf8)
        let accepted = recent != editor.coordinator.recentCompletionIDs
        XCTAssertTrue(view.text == app.session.text)
        print(String(format: "COLON %@ handler %.6f layout %.6f active %d delayed %d literal %d heart %d accepted %d",
                     name, handler, total, atLayout ? 1 : 0, afterDelay ? 1 : 0, preserved ? 1 : 0,
                     heart ? 1 : 0, accepted ? 1 : 0))
        // Record the expected control failure explicitly. Never lose its timings.
        XCTAssertTrue(preserved, "Return must leave a literal colon followed by one newline")
        XCTAssertFalse(accepted, "Return unexpectedly accepted a suggestion")
    }
}
