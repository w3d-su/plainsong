import AppKit
@testable import EditorKit
@testable import MarkdownCore
@testable import Plainsong
import SwiftUI
import WorkspaceKit
import XCTest

@MainActor
extension AppBackedEditorPerformanceTests {
    struct Fixture {
        let window: NSWindow
        let hostingView: NSView
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator
    }

    struct AppFixture {
        let editor: Fixture
        let appState: AppState
        let session: DocumentSession
        let rootURL: URL
        let documentURL: URL
    }

    static var isContinuousIntegration: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["CI"] == "true" || environment["GITHUB_ACTIONS"] == "true"
    }

    static func fixtureText(_ path: String) throws -> String {
        let path = path as NSString
        let file = path.lastPathComponent as NSString
        let fileExtension = file.pathExtension
        let resourceName = file.deletingPathExtension
        let subdirectory = path.deletingLastPathComponent
        let url = try XCTUnwrap(Bundle(for: AppBackedEditorPerformanceTests.self).url(
            forResource: resourceName,
            withExtension: fileExtension,
            subdirectory: subdirectory
        ))
        return try String(contentsOf: url, encoding: .utf8)
    }

    func makeHostedFixture(editor: some View) async throws -> Fixture {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 240)
        let hostingController = NSHostingController(rootView: editor.frame(
            width: frame.width,
            height: frame.height
        ))
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = hostingController
        window.makeKeyAndOrderFront(nil)
        let textView = try await waitForTextView(in: hostingController.view)
        let coordinator = try XCTUnwrap(textView.textDelegate as? MarkdownTextViewCoordinator)
        return Fixture(
            window: window,
            hostingView: hostingController.view,
            textView: textView,
            coordinator: coordinator
        )
    }

    func makeAppFixture(
        source: String,
        directoryPrefix: String,
        fileName: String,
        syntaxTheme: MarkdownSyntaxTheme? = nil,
        customTheme: CustomThemeDocument? = nil,
        backdrop: EditorThemeBackdrop = .none
    ) async throws -> AppFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(directoryPrefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: directory)
        let rootURL = authority.canonicalRootURL
        let documentURL = rootURL.appendingPathComponent(fileName)
        try source.write(to: documentURL, atomically: true, encoding: .utf8)

        let session = DocumentSession(text: source, url: documentURL, fileKind: .markdown)
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        let location = try authority.location(relativePath: fileName)
        let read = try MarkdownFileStore().loadResult(at: location)
        appState.registry.table[session: ObjectIdentifier(session)]
            .anchoredFileBinding = AnchoredWorkspaceSessionFileBinding(
                location: location,
                identity: read.metadata.identity,
                sha256Digest: read.sha256Digest
            )
        appState.registry.setWarmSession(session, at: documentURL.standardizedFileURL)
        appState.recordKnownDiskText(source, for: documentURL)
        let binding = appState.editorDocumentBinding(for: session)
        let editor = MarkdownEditorView(
            text: binding.text,
            fileKind: .markdown,
            syntaxTheme: syntaxTheme,
            customTheme: customTheme,
            showsLineNumbers: false,
            documentIdentity: AppState.editorDocumentIdentity(for: documentURL),
            documentBindingID: binding.id,
            onDocumentBindingLifecycle: binding.onLifecycle,
            documentSourceContract: binding.sourceContract
        )
        // Only a theme with a backdrop changes the hierarchy every other test measures.
        let hosted: Fixture = if backdrop == .none {
            try await makeHostedFixture(editor: editor)
        } else {
            try await makeHostedFixture(
                editor: editor.background { ThemeBackdropBackground(backdrop: backdrop) }
            )
        }
        return AppFixture(
            editor: hosted,
            appState: appState,
            session: session,
            rootURL: rootURL,
            documentURL: documentURL
        )
    }

    func waitForTextView(in rootView: NSView) async throws -> MarkdownSTTextView {
        for _ in 0 ..< 200 {
            rootView.layoutSubtreeIfNeeded()
            if let textView = findTextView(in: rootView) {
                return textView
            }
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        return try XCTUnwrap(findTextView(in: rootView))
    }

    func findTextView(in view: NSView) -> MarkdownSTTextView? {
        if let textView = view as? MarkdownSTTextView {
            return textView
        }
        if let scrollView = view as? NSScrollView,
           let textView = scrollView.documentView as? MarkdownSTTextView
        {
            return textView
        }
        for subview in view.subviews {
            if let textView = findTextView(in: subview) {
                return textView
            }
        }
        return nil
    }

    func tearDownFixture(_ fixture: Fixture) {
        fixture.window.contentViewController = nil
        fixture.window.orderOut(nil)
    }

    func tearDownAppFixture(_ fixture: AppFixture) {
        tearDownFixture(fixture.editor)
        fixture.appState.registry.autosaveTask?.cancel()
        fixture.appState.shownSession.statisticsTask?.cancel()
        fixture.appState.windowState.completionWorkspaceTask?.cancel()
        try? FileManager.default.removeItem(at: fixture.rootURL)
    }

    func cancelScheduledAppWork(in appState: AppState) {
        appState.registry.autosaveTask?.cancel()
        appState.registry.autosaveTask = nil
        appState.shownSession.statisticsTask?.cancel()
        appState.windowState.completionWorkspaceTask?.cancel()
        appState.windowState.completionWorkspaceTask = nil
    }

    func assertHostedAppStateStaleIMEBoundary(
        caretLocation: Int,
        expectedPrefix: String
    ) async throws {
        let appFixture = try await makeAppFixture(
            source: "AoldB|suffix",
            directoryPrefix: "AppBackedEditorStaleIMEBoundaryTests",
            fileName: "boundary-\(caretLocation).md"
        )
        defer { tearDownAppFixture(appFixture) }
        await settleScheduledSwiftUIUpdate(in: appFixture.editor)

        try await assertAppBackedStaleIMEBoundaryReconciliation(
            in: appFixture,
            caretLocation: caretLocation,
            expectedPrefix: expectedPrefix
        )
    }

    func assertAppBackedStaleIMEBoundaryReconciliation(
        in fixture: AppFixture,
        caretLocation: Int,
        expectedPrefix: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let basePrefix = "AoldB"
        XCTAssertTrue(fixture.session.text.hasPrefix(basePrefix), file: file, line: line)
        let suffix = String(fixture.session.text.dropFirst(basePrefix.count))
        let currentSource = "A\u{1F9EA}B" + suffix
        let expectedSource = expectedPrefix + suffix
        fixture.appState.registry.editorDocumentSourceFullComparisonCounts.removeAll()
        fixture.editor.textView.textSelection = NSRange(location: caretLocation, length: 0)
        fixture.editor.textView.setMarkedText(
            "\u{310A}",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: .notFound
        )
        XCTAssertTrue(fixture.editor.textView.hasMarkedText(), file: file, line: line)

        fixture.appState.replaceDocumentText(currentSource, in: fixture.session)
        XCTAssertEqual(
            Array(fixture.session.text.utf16),
            Array(currentSource.utf16),
            file: file,
            line: line
        )
        fixture.editor.textView.insertText(
            "\u{81FA}e\u{0301}",
            replacementRange: .notFound
        )
        await settleScheduledSwiftUIUpdate(in: fixture.editor)

        XCTAssertFalse(fixture.editor.textView.hasMarkedText(), file: file, line: line)
        XCTAssertEqual(
            Array(fixture.session.text.utf16),
            Array(expectedSource.utf16),
            file: file,
            line: line
        )
        XCTAssertEqual(
            Array((fixture.editor.textView.text ?? "").utf16),
            Array(expectedSource.utf16),
            file: file,
            line: line
        )
        XCTAssertGreaterThan(
            fixture.appState.registry.editorDocumentSourceFullComparisonCounts[.applicationSource, default: 0],
            0,
            "App-source calibration did not observe its production stale comparison",
            file: file,
            line: line
        )
        XCTAssertGreaterThan(
            fixture.appState.registry.editorDocumentSourceFullComparisonCounts[.nativeView, default: 0],
            0,
            "Native-source calibration did not observe its production reconciliation comparison",
            file: file,
            line: line
        )
    }

    func assertNoFullSourceComparisons(
        in appState: AppState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            appState.registry.editorDocumentSourceFullComparisonCounts[.applicationSource, default: 0],
            0,
            file: file,
            line: line
        )
        XCTAssertEqual(
            appState.registry.editorDocumentSourceFullComparisonCounts[.nativeView, default: 0],
            0,
            file: file,
            line: line
        )
    }

    func settleScheduledSwiftUIUpdate(in fixture: Fixture) async {
        await Task.yield()
        fixture.hostingView.layoutSubtreeIfNeeded()
    }

    func measureHostedUpdate(
        in fixture: Fixture,
        operation: () -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Double {
        let generationBefore = fixture.coordinator.preparedDocumentTransitionGeneration
        let highlightRevisionBefore = fixture.coordinator.highlightRevision
        let sourceRevisionBefore = fixture.coordinator.currentInstalledSourceSnapshot?.revision
        let start = DispatchTime.now().uptimeNanoseconds
        operation()
        await settleScheduledSwiftUIUpdate(in: fixture)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        guard let generationBefore,
              let generationAfter = fixture.coordinator.preparedDocumentTransitionGeneration
        else {
            XCTFail("Hosted public editor did not expose a prepared update generation", file: file, line: line)
            return elapsed
        }
        XCTAssertGreaterThanOrEqual(
            generationAfter,
            generationBefore,
            "Hosted public editor transition generation regressed",
            file: file,
            line: line
        )
        XCTAssertTrue(
            fixture.coordinator.isPreparedDocumentInstalled,
            "Hosted public editor lost its installed document state",
            file: file,
            line: line
        )
        let highlightRevisionAfter = fixture.coordinator.highlightRevision
        XCTAssertTrue(
            highlightRevisionAfter > highlightRevisionBefore || generationAfter > generationBefore,
            "Hosted editor post-edit update did not run",
            file: file,
            line: line
        )
        if !fixture.textView.hasMarkedText() {
            XCTAssertTrue(
                fixture.coordinator.isNativeSourceSynchronized,
                "Hosted public editor did not synchronize committed input",
                file: file,
                line: line
            )
            if let sourceRevisionBefore,
               let sourceRevisionAfter = fixture.coordinator.currentInstalledSourceSnapshot?.revision
            {
                XCTAssertGreaterThan(
                    sourceRevisionAfter,
                    sourceRevisionBefore,
                    "Hosted public editor did not publish committed input to the session",
                    file: file,
                    line: line
                )
            }
        }
        return elapsed
    }

    func measureDocumentSessionPublication(_ operation: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        operation()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    func measureMarkedTextUpdates(in fixture: Fixture) async -> [Double] {
        fixture.textView.textSelection = NSRange(location: 3, length: 0)
        let first = await measureHostedUpdate(in: fixture) {
            fixture.textView.setMarkedText(
                "\u{310A}",
                selectedRange: NSRange(location: 1, length: 0),
                replacementRange: .notFound
            )
        }
        let second = await measureHostedUpdate(in: fixture) {
            fixture.textView.setMarkedText(
                "\u{310A}\u{3128}",
                selectedRange: NSRange(location: 2, length: 0),
                replacementRange: .notFound
            )
        }
        let third = await measureHostedUpdate(in: fixture) {
            fixture.textView.setMarkedText(
                "\u{310A}\u{3128}\u{02CB}",
                selectedRange: NSRange(location: 3, length: 0),
                replacementRange: .notFound
            )
        }
        let commit = await measureHostedUpdate(in: fixture) {
            fixture.textView.insertText("\u{8A3B}e\u{0301}", replacementRange: .notFound)
        }
        return [first, second, third, commit]
    }

    func assertFrameBudget(
        _ latency: Double,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard latency < 16 else {
            let message = String(
                format: "WS3B PERF %@ %.3f ms exceeded 16 ms budget",
                label,
                latency
            )
            if Self.isContinuousIntegration {
                print("\(message) on CI; informational per risk R15")
            } else {
                XCTFail(message, file: file, line: line)
            }
            return
        }
    }
}
