import AppKit
import EditorKit
@testable import Plainsong
import XCTest

/// The ASCII Glass theme's preferences, motion rules and backdrop (agent.md §11).
@MainActor
final class ASCIIGlassThemeTests: XCTestCase {
    func testThemeSelectionDrivesTheBackdropAndThePreviewTheme() throws {
        let preferences = try makePreferences()
        XCTAssertFalse(preferences.drawsASCIIGlassBackdrop)
        XCTAssertEqual(preferences.previewDocumentTheme, preferences.previewTheme.rawValue)

        preferences.setEditorTheme(.asciiGlass)
        XCTAssertTrue(preferences.drawsASCIIGlassBackdrop)
        XCTAssertEqual(preferences.previewDocumentTheme, "ascii-glass")

        preferences.setThemeBackgroundAnimationEnabled(false)
        XCTAssertEqual(preferences.previewDocumentTheme, "ascii-glass still")

        preferences.setEditorTheme(.graphite)
        XCTAssertFalse(preferences.drawsASCIIGlassBackdrop)
        XCTAssertEqual(preferences.previewDocumentTheme, preferences.previewTheme.rawValue)
    }

    func testExportFollowsTheSystemWhileASCIIGlassDisablesPreviewAppearance() throws {
        let preferences = try makePreferences()
        preferences.setPreviewTheme(.dark)
        XCTAssertEqual(preferences.exportPreviewTheme, .dark)

        preferences.setEditorTheme(.asciiGlass)
        XCTAssertEqual(preferences.exportPreviewTheme, .system)
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        XCTAssertEqual(ExportHTMLTheme.resolve(preferences.exportPreviewTheme, appearance: light), .light)

        preferences.setEditorTheme(.standard)
        XCTAssertEqual(preferences.exportPreviewTheme, .dark)
    }

    func testAnimationPreferencePersistsAndDefaultsOn() throws {
        let suiteName = "PlainsongASCIIGlass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = PlainsongPreferences(userDefaults: defaults)
        XCTAssertTrue(first.themeBackgroundAnimationEnabled)
        first.setEditorTheme(.asciiGlass)
        first.setThemeBackgroundAnimationEnabled(false)

        let relaunched = PlainsongPreferences(userDefaults: defaults)
        XCTAssertEqual(relaunched.editorTheme, .asciiGlass)
        XCTAssertFalse(relaunched.themeBackgroundAnimationEnabled)
    }

    func testMotionNeedsThePreferenceAVisibleWindowAndNoReducingSetting() {
        let moving = ASCIIGlassMotionPolicy(isWindowVisible: true)
        XCTAssertTrue(moving.animates)

        var policy = moving
        policy.prefersAnimation = false
        XCTAssertFalse(policy.animates)
        policy = moving
        policy.reduceMotion = true
        XCTAssertFalse(policy.animates)
        policy = moving
        policy.lowPowerMode = true
        XCTAssertFalse(policy.animates)
        policy = moving
        policy.isWindowVisible = false
        XCTAssertFalse(policy.animates)
    }

    func testBackdropHoldsStillOutsideAWindowAndFollowsSystemSettings() {
        let view = ASCIIGlassBackdropView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertFalse(view.isAnimating, "A view in no window is not visible")
        XCTAssertFalse(view.motionPolicy.isWindowVisible)

        view.readSystemSettings = {
            ASCIIGlassSystemSettings(reduceMotion: true, lowPowerMode: true, increaseContrast: true)
        }
        XCTAssertTrue(view.motionPolicy.reduceMotion)
        XCTAssertTrue(view.motionPolicy.lowPowerMode)
        XCTAssertFalse(view.artwork.showsDecoration, "Increase Contrast keeps only the glass")

        view.readSystemSettings = {
            ASCIIGlassSystemSettings(reduceMotion: false, lowPowerMode: false, increaseContrast: false)
        }
        XCTAssertTrue(view.artwork.showsDecoration)
        view.prefersAnimation = false
        XCTAssertFalse(view.motionPolicy.prefersAnimation)
        XCTAssertFalse(view.isAnimating)
    }

    func testBackdropTakesNoClicksAndIsHiddenFromAccessibility() {
        let view = ASCIIGlassBackdropView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        XCTAssertNil(view.hitTest(NSPoint(x: 100, y: 100)))
        XCTAssertFalse(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityChildren()?.count, 0)

        let card = ASCIIGlassPaneCardView(cornerRadius: 12)
        card.frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        XCTAssertNil(card.hitTest(NSPoint(x: 100, y: 100)))
        XCTAssertFalse(card.isAccessibilityElement())
    }

    func testPauseHoldsTheFrameAndResumeContinuesFromIt() {
        let artwork = ASCIIGlassArtwork()
        XCTAssertEqual(Set(artwork.glyphAnimationKeys), ["ripple", "brightness"])
        XCTAssertFalse(artwork.isPaused)

        artwork.pause()
        XCTAssertTrue(artwork.isPaused)
        let held = artwork.root.timeOffset
        XCTAssertGreaterThan(held, 0)
        artwork.pause()
        XCTAssertEqual(artwork.root.timeOffset, held, "A second pause keeps the held frame")

        artwork.resume()
        XCTAssertFalse(artwork.isPaused)
        XCTAssertEqual(artwork.root.speed, 1)
        let resumedTime = artwork.root.convertTime(CACurrentMediaTime(), from: nil)
        XCTAssertEqual(resumedTime, held, accuracy: 0.5, "Resuming continues from the held frame")
    }

    func testGridCoversTheViewWithOneSpareCell() {
        let grid = ASCIIGlassArtwork.gridSize(for: CGSize(width: 140, height: 200))
        XCTAssertEqual(grid.columns, 11)
        XCTAssertEqual(grid.rows, 11)

        let artwork = ASCIIGlassArtwork()
        artwork.layout(bounds: CGRect(x: 0, y: 0, width: 141, height: 201), scale: 2)
        XCTAssertEqual(artwork.gridSize.columns, 12)
        XCTAssertEqual(artwork.gridSize.rows, 12)
    }

    func testRippleRestsOnTheDotAndCrestsThroughTheRamp() {
        let indices = ASCIIGlassArtwork.rippleGlyphIndices()
        XCTAssertEqual(indices.count, 32)
        XCTAssertEqual(indices.first, ASCIIGlassArtwork.glyphRamp.count - 1, "The crest starts the period")
        XCTAssertTrue(indices.allSatisfy { ASCIIGlassArtwork.glyphRamp.indices.contains($0) })
        XCTAssertGreaterThan(indices.filter { $0 == 0 }.count, indices.count / 2, "Mostly the resting dot")

        let third = ASCIIGlassArtwork.contentsRect(glyph: 3)
        let width = 1 / CGFloat(ASCIIGlassArtwork.glyphRamp.count)
        XCTAssertEqual(third.minX, 3 * width, accuracy: 0.0001)
        XCTAssertEqual(third.width, width, accuracy: 0.0001)
        XCTAssertNotNil(ASCIIGlassArtwork.glyphAtlas(scale: 2))
    }

    private func makePreferences() throws -> PlainsongPreferences {
        let suiteName = "PlainsongASCIIGlass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return PlainsongPreferences(userDefaults: defaults)
    }
}
