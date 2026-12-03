import AppKit
import EditorKit
@testable import Plainsong
import XCTest

@MainActor
final class ASCIIGlassThemeTests: XCTestCase {
    func testPreviewDocumentThemeFollowsTheGlassSelectionAndMotionToggle() throws {
        let fixture = try Fixture()
        XCTAssertEqual(fixture.preferences.previewDocumentTheme, "system")
        XCTAssertFalse(fixture.preferences.drawsASCIIGlassBackdrop)

        fixture.preferences.setEditorTheme(.asciiGlass)
        XCTAssertTrue(fixture.preferences.drawsASCIIGlassBackdrop)
        XCTAssertEqual(fixture.preferences.previewDocumentTheme, "ascii-glass")

        fixture.preferences.setThemeBackgroundAnimationEnabled(false)
        XCTAssertEqual(fixture.preferences.previewDocumentTheme, "ascii-glass still")

        // The preview appearance picker no longer reaches the page while glass is active.
        fixture.preferences.setPreviewTheme(.dark)
        XCTAssertEqual(fixture.preferences.previewDocumentTheme, "ascii-glass still")

        fixture.preferences.setEditorTheme(.standard)
        XCTAssertEqual(fixture.preferences.previewDocumentTheme, "dark")
    }

    func testAnimationTogglePersistsAndDefaultsToOn() throws {
        let fixture = try Fixture()
        XCTAssertTrue(fixture.preferences.themeBackgroundAnimationEnabled)
        fixture.preferences.setThemeBackgroundAnimationEnabled(false)
        XCTAssertFalse(fixture.preferences.themeBackgroundAnimationEnabled)
        XCTAssertEqual(
            fixture.preferences.userDefaults.object(forKey: "Plainsong.settings.themeBackgroundAnimationEnabled") as? Bool,
            false
        )
        let reloaded = PlainsongPreferences(
            userDefaults: fixture.preferences.userDefaults,
            editorThemeLibrary: fixture.library
        )
        XCTAssertFalse(reloaded.themeBackgroundAnimationEnabled)
    }

    func testMotionPolicyRequiresCalmSystemAndVisibleWindow() {
        var policy = ASCIIGlassMotionPolicy()
        XCTAssertFalse(policy.animates, "a hidden window never animates")

        policy.isWindowVisible = true
        XCTAssertTrue(policy.animates)

        policy.reduceMotion = true
        XCTAssertFalse(policy.animates)
        policy.reduceMotion = false

        policy.lowPowerMode = true
        XCTAssertFalse(policy.animates)
        policy.lowPowerMode = false

        policy.prefersAnimation = false
        XCTAssertFalse(policy.animates)
    }

    func testBackdropStartsPausedAndFollowsThePolicy() {
        let view = ASCIIGlassBackdropView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        view.readSystemSettings = {
            ASCIIGlassSystemSettings(reduceMotion: false, lowPowerMode: false, increaseContrast: false)
        }
        // No window: occluded state is unknown, so the artwork holds still.
        XCTAssertFalse(view.isAnimating)

        view.prefersAnimation = false
        XCTAssertFalse(view.motionPolicy.animates)
        view.prefersAnimation = true

        view.readSystemSettings = {
            ASCIIGlassSystemSettings(reduceMotion: true, lowPowerMode: false, increaseContrast: false)
        }
        view.refreshSystemSettings()
        XCTAssertFalse(view.motionPolicy.animates)
        XCTAssertFalse(view.isAnimating)
    }

    func testArtworkRippleProducesAVariedField() {
        let indices = ASCIIGlassArtwork.rippleGlyphIndices()
        XCTAssertEqual(indices.count, 36)
        // The resting dot dominates and the crest climbs the ramp and falls back.
        XCTAssertEqual(indices.filter { $0 == 0 }.count, indices.count / 2, accuracy: indices.count / 3)
        XCTAssertTrue(indices.contains(ASCIIGlassArtwork.glyphRamp.count - 1))
        XCTAssertEqual(indices.first, ASCIIGlassArtwork.glyphRamp.count - 1, "phase zero is the crest peak")
        // Every index is a valid atlas cell.
        XCTAssertTrue(indices.allSatisfy { (0 ..< ASCIIGlassArtwork.glyphRamp.count).contains($0) })
    }

    func testGlyphAtlasRendersOneCellPerRampGlyph() {
        let atlas = ASCIIGlassArtwork.glyphAtlas(scale: 2)
        XCTAssertNotNil(atlas)
        guard let atlas else { return }
        let cellWidth = Int(ASCIIGlassArtwork.cellSize.width * 2)
        XCTAssertEqual(atlas.width, cellWidth * ASCIIGlassArtwork.glyphRamp.count)
        XCTAssertEqual(atlas.height, Int(ASCIIGlassArtwork.cellSize.height * 2))
        // The densest glyph's cell carries ink; the dot's cell is nearly empty.
        let bitmap = NSBitmapImageRep(cgImage: atlas)
        func ink(inGlyph index: Int) -> Int {
            var total = 0
            let startX = index * cellWidth
            for x in startX ..< startX + cellWidth {
                for y in 0 ..< atlas.height {
                    if bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0 > 0.5 {
                        total += 1
                    }
                }
            }
            return total
        }
        XCTAssertGreaterThan(ink(inGlyph: ASCIIGlassArtwork.glyphRamp.count - 1), ink(inGlyph: 0) * 4)
    }

    @MainActor
    private struct Fixture {
        let directory: URL
        let library: EditorThemeLibrary
        let preferences: PlainsongPreferences

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("plainsong-aglass-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("Library/Application Support/Plainsong/Themes", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            library = EditorThemeLibrary(directory: directory)
            let suiteName = "PlainsongASCIIGlass.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            preferences = PlainsongPreferences(userDefaults: defaults, editorThemeLibrary: library)
        }
    }
}
