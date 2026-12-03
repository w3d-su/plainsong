import AppKit
@testable import Plainsong
import XCTest

@MainActor
final class AppAppearanceTests: XCTestCase {
    func testAppearanceDefaultsToSystemAndPersists() throws {
        let defaults = try makeDefaults()
        let first = PlainsongPreferences(userDefaults: defaults)
        XCTAssertEqual(first.appAppearance, .system)

        var changes = 0
        first.onChange = { changes += 1 }
        first.setAppAppearance(.dark)
        first.setAppAppearance(.dark)
        XCTAssertEqual(changes, 1, "an unchanged value does not notify")
        XCTAssertEqual(PlainsongPreferences(userDefaults: defaults).appAppearance, .dark)

        defaults.set("sepia", forKey: PlainsongPreferences.Keys.appAppearance)
        XCTAssertEqual(PlainsongPreferences(userDefaults: defaults).appAppearance, .system)
    }

    func testAppearanceMapsToAppKitAppearanceNames() {
        XCTAssertNil(AppAppearance.system.appearanceName, "System leaves NSApp.appearance unset")
        XCTAssertEqual(AppAppearance.light.appearanceName, .aqua)
        XCTAssertEqual(AppAppearance.dark.appearanceName, .darkAqua)
        XCTAssertEqual(AppAppearance.allCases.map(\.displayName), ["System", "Light", "Dark"])
    }

    func testControllerAppliesTheSavedAppearanceThenEveryChange() throws {
        let defaults = try makeDefaults()
        defaults.set(AppAppearance.dark.rawValue, forKey: PlainsongPreferences.Keys.appAppearance)
        let preferences = PlainsongPreferences(userDefaults: defaults)
        let recorder = AppliedAppearanceRecorder()
        let controller = AppAppearanceController { recorder.names.append($0?.name) }

        controller.applyCurrentAppearance()
        XCTAssertEqual(recorder.names, [], "nothing to apply before binding")

        controller.bind(to: preferences)
        XCTAssertEqual(recorder.names, [.darkAqua])

        preferences.setAppAppearance(.light)
        preferences.setAppAppearance(.light)
        preferences.setAppAppearance(.system)
        XCTAssertEqual(recorder.names, [.darkAqua, .aqua, nil])

        controller.applyCurrentAppearance()
        XCTAssertEqual(recorder.names, [.darkAqua, .aqua, nil, nil])
    }

    func testPreviewSystemThemeIsLabelledAutomatic() {
        XCTAssertEqual(
            PlainsongPreferences.PreviewTheme.allCases.map(\.displayName),
            ["Automatic", "Light", "Dark"]
        )
        XCTAssertEqual(PlainsongPreferences.PreviewTheme.system.rawValue, "system", "stored value is unchanged")
    }

    /// Reads the hosted app's real menu only; choosing an item would write the host's defaults.
    func testViewMenuOffersAppearanceAndEditorThemeSubmenus() async throws {
        // The hosted app builds its real SwiftUI command menu on the main run loop.
        for _ in 0 ..< 100 {
            if viewMenu()?.items.contains(where: { $0.title == "Editor Theme" }) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let view = try XCTUnwrap(viewMenu())
        let titles = view.items.map(\.title)
        let search = try XCTUnwrap(titles.firstIndex(of: "Toggle Workspace Search"), "\(titles)")
        let appearanceIndex = try XCTUnwrap(titles.firstIndex(of: "Appearance"), "\(titles)")
        XCTAssertLessThan(search, appearanceIndex)
        XCTAssertEqual(titles.firstIndex(of: "Editor Theme"), appearanceIndex + 1)

        let appearance = try XCTUnwrap(view.items[appearanceIndex].submenu)
        let appearanceChoices = appearance.items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }
        XCTAssertEqual(appearanceChoices.map(\.title), ["System", "Light", "Dark"])
        XCTAssertEqual(appearanceChoices.filter { $0.state == .on }.count, 1)
        XCTAssertTrue(appearanceChoices.allSatisfy(\.keyEquivalent.isEmpty))

        let editorTheme = try XCTUnwrap(view.items[appearanceIndex + 1].submenu)
        let themeChoices = editorTheme.items
            .filter { !$0.isSeparatorItem && !$0.isSectionHeader }
            .map(\.title)
        XCTAssertEqual(Array(themeChoices.prefix(2)), ["Plainsong", "Graphite"])
    }

    private func viewMenu() -> NSMenu? {
        NSApp.mainMenu?.items.first { $0.title == "View" }?.submenu
    }

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "PlainsongAppAppearanceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: suiteName)
        }
        return defaults
    }
}

@MainActor
private final class AppliedAppearanceRecorder {
    var names: [NSAppearance.Name?] = []
}
