import AppKit
import EditorKit
@testable import Plainsong
import PreviewKit
import XCTest

@MainActor
final class ASCIIFrostThemeTests: XCTestCase {
    func testAppThemeAppliesItsWholePresetAndPersists() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        XCTAssertEqual(fixture.preferences.appTheme, .plainsong)
        XCTAssertEqual(fixture.preferences.editorTheme, .standard)
        XCTAssertEqual(fixture.preferences.previewTheme, .system)

        fixture.preferences.setAppTheme(.asciiFrost)

        XCTAssertEqual(fixture.preferences.appTheme, .asciiFrost)
        XCTAssertEqual(fixture.preferences.editorTheme, .asciiFrost)
        XCTAssertEqual(fixture.preferences.editorThemeIdentifier, "builtin-ascii-frost")
        XCTAssertEqual(fixture.preferences.previewTheme, .asciiFrost)
        XCTAssertTrue(fixture.preferences.showsASCIIFrostTheme)

        let reloaded = fixture.makePreferences()
        XCTAssertEqual(reloaded.appTheme, .asciiFrost)
        XCTAssertEqual(reloaded.editorTheme, .asciiFrost)
        XCTAssertEqual(reloaded.previewTheme, .asciiFrost)

        reloaded.setAppTheme(.plainsong)
        XCTAssertEqual(reloaded.appTheme, .plainsong)
        XCTAssertEqual(reloaded.editorTheme, .standard)
        XCTAssertEqual(reloaded.previewTheme, .system)
    }

    func testAnimationPreferenceDefaultsOnAndSelectsTheStillPreviewTheme() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        XCTAssertTrue(fixture.preferences.animatesThemeBackground)
        fixture.preferences.setAppTheme(.asciiFrost)
        XCTAssertEqual(fixture.preferences.previewThemeIdentifier(), "ascii-frost")

        fixture.preferences.setAnimatesThemeBackground(false)
        XCTAssertEqual(fixture.preferences.previewThemeIdentifier(), "ascii-frost-still")
        XCTAssertEqual(
            fixture.preferences.previewThemeIdentifier(pausesMotion: true),
            "ascii-frost-still"
        )

        let reloaded = fixture.makePreferences()
        XCTAssertFalse(reloaded.animatesThemeBackground)
        XCTAssertEqual(reloaded.previewThemeIdentifier(), "ascii-frost-still")
    }

    func testNativeMotionVetoUsesTheStillPreviewWithoutChangingReduceMotionTheme() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        fixture.preferences.setAppTheme(.asciiFrost)
        fixture.preferences.setAnimatesThemeBackground(true)
        XCTAssertEqual(
            fixture.preferences.previewThemeIdentifier(pausesMotion: true),
            "ascii-frost-still"
        )
        XCTAssertEqual(fixture.preferences.previewThemeIdentifier(), "ascii-frost")
    }

    func testUnknownStoredThemeFallsBackWithoutRewritingIt() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        fixture.defaults.set("future-theme", forKey: PlainsongPreferences.Keys.appTheme)
        fixture.defaults.removeObject(forKey: PlainsongPreferences.Keys.animatesThemeBackground)
        let preferences = fixture.makePreferences()

        XCTAssertEqual(preferences.appTheme, .plainsong)
        XCTAssertTrue(preferences.animatesThemeBackground)
        XCTAssertEqual(
            fixture.defaults.string(forKey: PlainsongPreferences.Keys.appTheme),
            "future-theme"
        )
    }

    func testSelectingTheCurrentPresetDoesNotPublishAgain() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        fixture.preferences.setAppTheme(.asciiFrost)
        var changeCount = 0
        fixture.preferences.onChange = { changeCount += 1 }

        fixture.preferences.setAppTheme(.asciiFrost)
        XCTAssertEqual(changeCount, 0)

        fixture.preferences.setAnimatesThemeBackground(!fixture.preferences.animatesThemeBackground)
        XCTAssertEqual(changeCount, 1)
    }

    func testMotionPolicyStopsForEverySystemVetoAndUsesOpaqueFallback() {
        let enabled = ASCIIFrostMotionPolicy(userEnabled: true)
        XCTAssertTrue(enabled.shouldAnimate)
        XCTAssertFalse(enabled.usesOpaqueFallback)

        XCTAssertFalse(ASCIIFrostMotionPolicy(userEnabled: false).shouldAnimate)
        XCTAssertFalse(ASCIIFrostMotionPolicy(userEnabled: true, reduceMotion: true).shouldAnimate)
        XCTAssertFalse(ASCIIFrostMotionPolicy(userEnabled: true, lowPowerMode: true).shouldAnimate)
        XCTAssertFalse(ASCIIFrostMotionPolicy(userEnabled: true, applicationActive: false).shouldAnimate)
        XCTAssertFalse(ASCIIFrostMotionPolicy(userEnabled: true, windowVisible: false).shouldAnimate)

        let reducedTransparency = ASCIIFrostMotionPolicy(
            userEnabled: true,
            reduceTransparency: true
        )
        XCTAssertTrue(reducedTransparency.usesOpaqueFallback)
        XCTAssertFalse(reducedTransparency.shouldAnimate)

        let increasedContrast = ASCIIFrostMotionPolicy(
            userEnabled: true,
            increaseContrast: true
        )
        XCTAssertTrue(increasedContrast.usesOpaqueFallback)
        XCTAssertFalse(increasedContrast.shouldAnimate)
    }

    func testPreviewMotionOnlyUsesVetoesCSSCannotObserve() {
        var environment = ASCIIFrostMotionEnvironment()
        XCTAssertFalse(environment.pausesPreviewMotion)

        environment.reduceMotion = true
        XCTAssertFalse(environment.pausesPreviewMotion)
        environment.reduceTransparency = true
        XCTAssertFalse(environment.pausesPreviewMotion)
        environment.increaseContrast = true
        XCTAssertFalse(environment.pausesPreviewMotion)

        environment.lowPowerMode = true
        XCTAssertTrue(environment.pausesPreviewMotion)
        environment.lowPowerMode = false
        environment.applicationActive = false
        XCTAssertTrue(environment.pausesPreviewMotion)
        environment.applicationActive = true
        environment.windowVisible = false
        XCTAssertTrue(environment.pausesPreviewMotion)
    }

    func testFrostExportThemeStaysFrozenWhenSystemAppearanceChanges() throws {
        let aqua = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkAqua = try XCTUnwrap(NSAppearance(named: .darkAqua))

        XCTAssertEqual(ExportHTMLTheme.resolve(.asciiFrost, appearance: aqua), .asciiFrost)
        XCTAssertEqual(ExportHTMLTheme.resolve(.asciiFrost, appearance: darkAqua), .asciiFrost)
        XCTAssertEqual(ExportHTMLAppearance.resolve(aqua), .light)
        XCTAssertEqual(ExportHTMLAppearance.resolve(darkAqua), .dark)
    }

    @MainActor
    private final class Fixture {
        let suiteName: String
        let defaults: UserDefaults
        let directory: URL
        let library: EditorThemeLibrary
        var preferences: PlainsongPreferences

        init() throws {
            suiteName = "PlainsongASCIIFrostThemeTests.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("plainsong-ascii-frost-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            library = EditorThemeLibrary(directory: directory)
            preferences = PlainsongPreferences(userDefaults: defaults, editorThemeLibrary: library)
        }

        func makePreferences() -> PlainsongPreferences {
            PlainsongPreferences(userDefaults: defaults, editorThemeLibrary: library)
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
