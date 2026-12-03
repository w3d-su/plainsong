import Foundation
@testable import Plainsong
import SwiftUI
import XCTest

@MainActor
final class WorkspaceThemeTests: XCTestCase {
    func testEmptyWorkspaceRendersInBothAppearances() throws {
        let suite = "WorkspaceThemeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(
            lastOpenedFileStore: MemoryLastOpenedFileStore(),
            recentItemStore: MemoryRecentItemStore(),
            shouldRestoreLastOpenedFile: false,
            userDefaults: defaults
        )
        state.preferences.setWorkspaceTheme(.phosphorTide)
        state.preferences.setAnimatesTide(false)
        for scheme in [ColorScheme.light, .dark] {
            let empty = EmptyEditorState()
                .modifier(WorkspaceThemeScope(preferences: state.preferences))
                .environmentObject(state)
                .environment(\.colorScheme, scheme)
                .frame(width: 780, height: 420)
            let image = try XCTUnwrap(ImageRenderer(content: empty).nsImage)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Phosphor Tide \(scheme == .dark ? "dark" : "light")"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testMotionOffDrawsTheStillFrameAtBothArtworkSizes() throws {
        for compact in [false, true] {
            let moving = try pixels(of: TideWaveFrame(phase: .pi / 2, compact: compact))
            let still = try pixels(of: TideWaveFrame(phase: 0, compact: compact))
            let waves = TideWaves(compact: compact)
            let paused = try pixels(of: waves.environment(\.animatesTide, false).environment(
                \.controlActiveState,
                .key
            ))
            XCTAssertNotEqual(still, moving)
            XCTAssertEqual(still, paused)
            XCTAssertEqual(still, try pixels(of: waves.environment(\.controlActiveState, .inactive)))
        }
    }

    private func pixels(of view: some View) throws -> Data {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark).frame(width: 180, height: 48))
        return try XCTUnwrap(renderer.cgImage?.dataProvider?.data) as Data
    }

    func testWorkspaceSelectionAndMotionPersistIndependentlyOfDocumentColors() throws {
        let suite = "WorkspaceThemeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PlainsongPreferences(userDefaults: defaults)
        XCTAssertEqual(preferences.workspaceTheme, .native)
        XCTAssertTrue(preferences.animatesTide)
        preferences.setEditorTheme(.graphite)
        preferences.setPreviewTheme(.light)
        let editorAppearance = preferences.editorAppearanceID
        preferences.onChange = { XCTFail("Workspace decoration should not schedule document work") }

        preferences.setWorkspaceTheme(.phosphorTide)
        preferences.setAnimatesTide(false)
        XCTAssertEqual(preferences.editorAppearanceID, editorAppearance)
        let restored = PlainsongPreferences(userDefaults: defaults)
        XCTAssertEqual(restored.workspaceTheme, .phosphorTide)
        XCTAssertFalse(restored.animatesTide)
        XCTAssertEqual(restored.editorTheme, .graphite)
        XCTAssertEqual(restored.previewTheme, .light)

        restored.setWorkspaceTheme(.native)
        restored.setWorkspaceTheme(.phosphorTide)
        XCTAssertFalse(restored.animatesTide)
        defaults.set("unknown", forKey: PlainsongPreferences.Keys.workspaceTheme)
        XCTAssertEqual(PlainsongPreferences(userDefaults: defaults).workspaceTheme, .native)
    }
}
