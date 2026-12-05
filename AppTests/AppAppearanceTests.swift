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
        view.update()
        let titles = view.items.map(\.title)
        let search = try XCTUnwrap(titles.firstIndex(of: "Toggle Workspace Search"), "\(titles)")
        let appearanceIndex = try XCTUnwrap(titles.firstIndex(of: "Appearance"), "\(titles)")
        XCTAssertLessThan(search, appearanceIndex)
        XCTAssertEqual(titles.firstIndex(of: "Editor Theme"), appearanceIndex + 1)

        // Neither submenu depends on a document, so both stay enabled whatever is open.
        let appearanceItem = view.items[appearanceIndex]
        let appearanceChoices = try choices(in: appearanceItem)
        XCTAssertEqual(appearanceChoices.map(\.title), ["System", "Light", "Dark"])

        let editorThemeItem = view.items[appearanceIndex + 1]
        let themeChoices = try choices(in: editorThemeItem)
        XCTAssertEqual(
            Array(themeChoices.map(\.title).prefix(5)),
            ["Plainsong", "Graphite", "Glacier Glass", "Dusk Glass", "Frosted Glass"]
        )

        for (parent, choices) in [(appearanceItem, appearanceChoices), (editorThemeItem, themeChoices)] {
            XCTAssertTrue(parent.isEnabled, "\(parent.title) is enabled")
            XCTAssertTrue(parent.keyEquivalent.isEmpty, "\(parent.title) has no shortcut")
            XCTAssertEqual(choices.filter { $0.state == .on }.count, 1, "one \(parent.title) choice is checked")
            for choice in choices {
                XCTAssertTrue(choice.isEnabled, "\(parent.title) › \(choice.title) is enabled")
                XCTAssertTrue(choice.keyEquivalent.isEmpty, "\(parent.title) › \(choice.title) has no shortcut")
            }
        }
    }

    /// The selectable items of `item`'s submenu, after the menu revalidates them.
    private func choices(in item: NSMenuItem) throws -> [NSMenuItem] {
        let submenu = try XCTUnwrap(item.submenu, "\(item.title) has a submenu")
        submenu.update()
        return submenu.items.filter { !$0.isSeparatorItem && !$0.isSectionHeader }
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
