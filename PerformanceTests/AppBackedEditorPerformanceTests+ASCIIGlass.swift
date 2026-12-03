import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

/// ASCII Glass (agent.md §11): the palette is built once and the backdrop moves in Core
/// Animation alone, with no per-frame main-thread work. A keystroke over the moving backdrop
/// should therefore cost what it costs over the still one. The arms are interleaved in pairs
/// because the development Mac is never idle (`docs/perf/2026-12-03-ascii-glass-typing.md`).
extension AppBackedEditorPerformanceTests {
    func testHostedASCIIGlassTypingOverAnimatedBackdropStaysUnderFrameBudget() async throws {
        let source = try Self.fixtureText("Fixtures/large-1mb.md")
        XCTAssertGreaterThanOrEqual(source.utf8.count, 1_048_576)
        let appFixture = try await makeAppFixture(
            source: source,
            directoryPrefix: "AppBackedASCIIGlassTyping",
            fileName: "large.md",
            syntaxTheme: .asciiGlass
        )
        defer { tearDownAppFixture(appFixture) }
        let fixture = appFixture.editor
        let backdrop = try installASCIIGlassBackdrop(behind: fixture)
        defer { backdrop.removeFromSuperview() }
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.textSelection = NSRange(location: 0, length: 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        await settleScheduledSwiftUIUpdate(in: fixture)
        for _ in 0 ..< 5 {
            _ = await typeOneCharacter(in: fixture)
        }

        var animated: [Double] = []
        var still: [Double] = []
        for _ in 0 ..< Self.asciiGlassTypingPairs {
            backdrop.artwork.resume()
            XCTAssertTrue(backdrop.isAnimating)
            await animated.append(typeOneCharacter(in: fixture))
            backdrop.artwork.pause()
            XCTAssertFalse(backdrop.isAnimating)
            await still.append(typeOneCharacter(in: fixture))
        }

        let animatedMedian = PerformanceBudgetTests.median(animated)
        let stillMedian = PerformanceBudgetTests.median(still)
        print(String(
            format: "THEME PERF hosted ascii-glass 1 MiB animated median %.3f max %.3f ms; "
                + "still median %.3f max %.3f ms (%d pairs)",
            animatedMedian,
            animated.max() ?? 0,
            stillMedian,
            still.max() ?? 0,
            Self.asciiGlassTypingPairs
        ))
        // The median: one keystroke that a busy machine delays says nothing about the theme.
        assertFrameBudget(animatedMedian, label: "ASCII Glass typing over the animated backdrop (median)")
    }

    private static let asciiGlassTypingPairs = 40

    private func typeOneCharacter(in fixture: Fixture) async -> Double {
        await measureHostedUpdate(in: fixture) {
            fixture.textView.insertText("a", replacementRange: .notFound)
        }
    }

    /// The window's own backdrop sits behind the whole document column; here it sits behind
    /// the hosted editor, whose ASCII Glass background is clear.
    private func installASCIIGlassBackdrop(behind fixture: Fixture) throws -> ASCIIGlassBackdropView {
        let content = try XCTUnwrap(fixture.window.contentView)
        let frameView = try XCTUnwrap(content.superview)
        let backdrop = ASCIIGlassBackdropView(frame: content.frame)
        backdrop.readSystemSettings = {
            ASCIIGlassSystemSettings(reduceMotion: false, lowPowerMode: false, increaseContrast: false)
        }
        frameView.addSubview(backdrop, positioned: .below, relativeTo: content)
        backdrop.layoutSubtreeIfNeeded()
        return backdrop
    }
}
