import AppKit
@testable import EditorKit
import MarkdownCore
@testable import Plainsong
import SwiftUI
import XCTest

@MainActor
final class AppBackedEditorPerformanceTests: XCTestCase {
    func testLargeAutosaveMainActorDuration() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAINSONG_RUN_AUTOSAVE_PROBE"] == "1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = try String(repeating: Self.fixtureText("Fixtures/large-1mb.md"), count: 10)
        let url = root.appendingPathComponent("draft.md")
        try Data(base.utf8).write(to: url)
        let session = DocumentSession(text: base, url: url, fileKind: .markdown)
        let state = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        for round in 0 ..< 5 {
            for prepare in round.isMultiple(of: 2) ? [false, true] : [true, false] {
                let next = base + "\n\(round) \(prepare)\n"
                session.replaceText(next, refreshStatistics: false)
                let prepared = prepare ? await PreparedAutosave.prepare(for: session) : nil
                XCTAssertEqual(prepared?.content(for: session) != nil, prepare)
                let start = ProcessInfo.processInfo.systemUptime
                try state.save(session: session, preparedAutosave: prepared)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                XCTAssertFalse(session.isDirty)
                XCTAssertEqual(try Data(contentsOf: url), Data(next.utf8))
                if round > 0 {
                    print(String(format: "AUTOSAVE main prepared=%d round=%d ms=%.2f", prepare ? 1 : 0, round, elapsed))
                }
            }
        }
    }

    func testAuthorizedDocumentPublicationInvariantsStayWithinFrameBudgetForOneMiBSource() throws {
        let persistedSource = try Self.fixtureText("Fixtures/large-1mb.md") + "\nA"
        XCTAssertGreaterThanOrEqual(persistedSource.utf8.count, 1_048_576)

        // Build independent buffers before timing so each sample exercises literal
        // source comparison without charging fixture allocation to the hot path.
        let exactNoOpSource = String(decoding: Array(persistedSource.utf8), as: UTF8.self)
        let editedSource = String(persistedSource.dropLast()) + "B"
        let restoredSource = String(decoding: Array(persistedSource.utf8), as: UTF8.self)
        let session = DocumentSession(text: persistedSource, fileKind: .markdown)

        let exactNoOpLatency = measureDocumentSessionPublication {
            session.replaceTextFromAuthorizedEditor(exactNoOpSource, refreshStatistics: false)
        }
        XCTAssertEqual(session.version, 0)
        XCTAssertFalse(session.isDirty)

        let sameLengthEditLatency = measureDocumentSessionPublication {
            session.replaceTextFromAuthorizedEditor(editedSource, refreshStatistics: false)
        }
        XCTAssertEqual(session.version, 1)
        XCTAssertTrue(session.isDirty)

        let persistedBaselineLatency = measureDocumentSessionPublication {
            session.replaceTextFromAuthorizedEditor(restoredSource, refreshStatistics: false)
        }
        XCTAssertEqual(session.version, 2)
        XCTAssertFalse(session.isDirty)

        print(String(
            format: "WS3B PERF authorized publication 1 MiB no-op %.3f ms, tail edit %.3f ms, baseline %.3f ms",
            exactNoOpLatency,
            sameLengthEditLatency,
            persistedBaselineLatency
        ))
        assertFrameBudget(exactNoOpLatency, label: "authorized exact no-op")
        assertFrameBudget(sameLengthEditLatency, label: "authorized same-length tail edit")
        assertFrameBudget(persistedBaselineLatency, label: "authorized persisted-baseline restore")
    }

    func testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget() async throws {
        #if PLAINSONG_UPDATE_VALIDATION
            let updateProbe = try await UpdateValidationProbe.begin()
        #endif
        let source = try "AoldB" + (Self.fixtureText("Fixtures/large-1mb.md"))
        XCTAssertGreaterThanOrEqual(source.utf8.count, 1_048_576)
        let appFixture = try await makeAppFixture(
            source: source,
            directoryPrefix: "AppBackedEditorPerformanceTests",
            fileName: "large.md"
        )
        defer { tearDownAppFixture(appFixture) }
        let fixture = appFixture.editor

        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: 0, length: 0)
        try await Task.sleep(nanoseconds: 100_000_000)
        await settleScheduledSwiftUIUpdate(in: fixture)

        try await assertAppBackedStaleIMEBoundaryReconciliation(
            in: appFixture,
            caretLocation: 1,
            expectedPrefix: "A\u{81FA}e\u{0301}\u{1F9EA}B"
        )
        cancelScheduledAppWork(in: appFixture.appState)
        try await Task.sleep(nanoseconds: 100_000_000)
        await settleScheduledSwiftUIUpdate(in: fixture)
        appFixture.appState.registry.editorDocumentSourceFullComparisonCounts.removeAll()
        assertNoFullSourceComparisons(in: appFixture.appState)
        fixture.textView.textSelection = NSRange(location: 0, length: 0)

        let ordinaryLatency = await measureHostedUpdate(in: fixture) {
            fixture.textView.insertText("a", replacementRange: .notFound)
        }
        let pairLatency = await measureHostedUpdate(in: fixture) {
            fixture.textView.insertText("(", replacementRange: .notFound)
        }
        let markedTextLatencies = await measureMarkedTextUpdates(in: fixture)
        #if PLAINSONG_UPDATE_VALIDATION
            updateProbe.finish("typing", values: [ordinaryLatency, pairLatency] + markedTextLatencies)
        #endif

        // Let the public view's debounced background highlight lifecycle drain too.
        // Its MainActor request preparation is source-size-independent; this delayed
        // cycle must also avoid the instrumented App/native whole-source comparisons.
        try await Task.sleep(nanoseconds: 100_000_000)
        await settleScheduledSwiftUIUpdate(in: fixture)

        XCTAssertTrue(appFixture.session.text.hasPrefix("a()\u{8A3B}e\u{0301}"))
        XCTAssertEqual(fixture.textView.text, appFixture.session.text)
        assertNoFullSourceComparisons(in: appFixture.appState)
        print(String(
            format: "WS3B PERF hosted public 1 MiB ordinary %.3f ms, pair %.3f ms, marked max %.3f ms",
            ordinaryLatency,
            pairLatency,
            markedTextLatencies.max() ?? 0
        ))
        assertFrameBudget(ordinaryLatency, label: "ordinary insertion")
        assertFrameBudget(pairLatency, label: "re-entrant pair insertion")
        for (index, latency) in markedTextLatencies.enumerated() {
            assertFrameBudget(latency, label: "marked-text update \(index + 1)")
        }
    }

    func testHostedCustomSelectionThemeTypingStaysUnderFrameBudget() async throws {
        let source = try Self.fixtureText("Fixtures/large-1mb.md")
        XCTAssertGreaterThanOrEqual(source.utf8.count, 1_048_576)
        let document = try CustomThemeValidation.validate(Data("""
        {"schemaVersion":1,"id":"ink","name":"Ink","light":{"editor":{"text":"#112233","background":"#FFFFFF","caret":"#000000","selection":"#224466"}}}
        """.utf8)).get()
        let resolved = MarkdownSyntaxTheme.resolving(document)
        let appFixture = try await makeAppFixture(
            source: source,
            directoryPrefix: "AppBackedCustomSelectionTyping",
            fileName: "large.md",
            syntaxTheme: resolved,
            customTheme: document
        )
        defer { tearDownAppFixture(appFixture) }
        let fixture = appFixture.editor
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: 0, length: 24)
        fixture.textView.layoutSubtreeIfNeeded()
        let scans = fixture.textView.selectionHighlightTreeScans
        XCTAssertGreaterThan(scans, 0)
        fixture.textView.layout()
        XCTAssertEqual(fixture.textView.selectionHighlightTreeScans, scans)
        fixture.textView.textSelection = NSRange(location: 0, length: 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        await settleScheduledSwiftUIUpdate(in: fixture)

        let ordinaryLatency = await measureHostedUpdate(in: fixture) {
            fixture.textView.insertText("a", replacementRange: .notFound)
        }
        print(String(
            format: "THEME PERF hosted custom-selection 1 MiB ordinary %.3f ms",
            ordinaryLatency
        ))
        assertFrameBudget(ordinaryLatency, label: "custom selection ordinary insertion")
    }

    /// Glacier Glass, the glass theme with the most layers (blur, limit and moving light),
    /// types over its backdrop with a clear editor background. The same insertions without
    /// the theme are printed beside it as a same-run baseline.
    func testHostedGlassThemeTypingStaysUnderFrameBudget() async throws {
        let source = try Self.fixtureText("Fixtures/large-1mb.md")
        XCTAssertGreaterThanOrEqual(source.utf8.count, 1_048_576)
        var standard: [Double] = []
        var glass: [Double] = []
        for round in 0 ..< 2 {
            // Alternate the order so neither theme always types into the warmer process.
            for usesGlass in round == 0 ? [false, true] : [true, false] {
                let latencies = try await ordinaryInsertionLatencies(in: source, glass: usesGlass)
                if usesGlass {
                    glass += latencies
                } else {
                    standard += latencies
                }
            }
        }
        print(String(
            format: "THEME PERF hosted 1 MiB ordinary: standard %@ ms; glacier-glass %@ ms",
            standard.map { String(format: "%.3f", $0) }.joined(separator: " "),
            glass.map { String(format: "%.3f", $0) }.joined(separator: " ")
        ))
        for (index, latency) in glass.enumerated() {
            assertFrameBudget(latency, label: "glacier glass ordinary insertion \(index + 1)")
        }
    }

    private func ordinaryInsertionLatencies(in source: String, glass: Bool) async throws -> [Double] {
        let appFixture = try await makeAppFixture(
            source: source,
            directoryPrefix: "AppBackedGlassThemeTyping",
            fileName: "large.md",
            syntaxTheme: glass ? .glass(.glacier) : nil,
            backdrop: glass ? .glass(.glacier, .init()) : .none
        )
        defer { tearDownAppFixture(appFixture) }
        let fixture = appFixture.editor
        let backdrop = glass ? glassBackdrop(in: fixture.hostingView) : nil
        if glass {
            let backdrop = try XCTUnwrap(backdrop, "the glass is behind the editor")
            // A test host in the background holds the light; type while it moves, the worst case.
            backdrop.keepsMovingForTesting = true
            XCTAssertTrue(backdrop.isMoving)
        }
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: 0, length: 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        await settleScheduledSwiftUIUpdate(in: fixture)
        var latencies: [Double] = []
        for _ in 0 ..< 5 {
            await latencies.append(measureHostedUpdate(in: fixture) {
                fixture.textView.insertText("a", replacementRange: .notFound)
            })
        }
        if let backdrop {
            // Occlusion and activation notifications arrive while the insertions run.
            XCTAssertTrue(backdrop.isMoving, "the light kept moving while the insertions were timed")
        }
        return latencies
    }

    private func glassBackdrop(in view: NSView) -> GlassBackdropView? {
        if let backdrop = view as? GlassBackdropView {
            return backdrop
        }
        for subview in view.subviews {
            if let backdrop = glassBackdrop(in: subview) {
                return backdrop
            }
        }
        return nil
    }

    func testHostedAppStateStaleIMEReplacementBoundariesPreserveExactUTF16() async throws {
        let scenarios: [(caretLocation: Int, expectedPrefix: String)] = [
            (1, "A\u{81FA}e\u{0301}\u{1F9EA}B"),
            (4, "A\u{1F9EA}\u{81FA}e\u{0301}B"),
        ]

        for scenario in scenarios {
            try await assertHostedAppStateStaleIMEBoundary(
                caretLocation: scenario.caretLocation,
                expectedPrefix: scenario.expectedPrefix
            )
        }
    }

    func testHostedSelectionOnlyClosingSkipLeavesAppAndDiskStateUnchanged() async throws {
        let source = "()"
        let appFixture = try await makeAppFixture(
            source: source,
            directoryPrefix: "AppBackedEditorSelectionTests",
            fileName: "selection.md"
        )
        defer { tearDownAppFixture(appFixture) }
        let fixture = appFixture.editor
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: 1, length: 0)
        await settleScheduledSwiftUIUpdate(in: fixture)
        appFixture.appState.registry.editorDocumentSourceFullComparisonCounts.removeAll()

        fixture.textView.insertText(")", replacementRange: .notFound)
        await settleScheduledSwiftUIUpdate(in: fixture)

        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 2, length: 0))
        XCTAssertEqual(fixture.textView.text, source)
        XCTAssertEqual(appFixture.session.text, source)
        XCTAssertEqual(appFixture.session.version, 0)
        XCTAssertFalse(appFixture.session.isDirty)
        XCTAssertNil(appFixture.appState.registry.autosaveTask)
        XCTAssertEqual(try String(contentsOf: appFixture.documentURL, encoding: .utf8), source)
        assertNoFullSourceComparisons(in: appFixture.appState)
    }
}
