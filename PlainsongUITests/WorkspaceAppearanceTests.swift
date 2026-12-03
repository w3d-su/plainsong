import XCTest

@MainActor
final class WorkspaceAppearanceTests: XCTestCase {
    func testSwitchWorkspaceThemeWithDocumentOpen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        app.launchEnvironment["PLAINSONG_DEBUG_WORKSPACE_SEARCH_FIXTURE"] = "ws4a-\(UUID().uuidString)"
        app.launch()
        defer { app.terminate() }
        app.activate()
        let editor = app.textViews["plainsong.editor.textView"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let source = try XCTUnwrap(editor.value as? String)

        let applicationMenu = app.menuBarItems["Plainsong"]
        applicationMenu.click()
        applicationMenu.menuItems["Settings…"].click()
        let appearance = app.buttons["Appearance"].firstMatch
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        appearance.click()
        let themeIdentifier = "plainsong.appearance.workspaceTheme"
        let picker = app.popUpButtons[themeIdentifier].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.click()
        app.menuItems["Phosphor Tide"].firstMatch.click()
        XCTAssertEqual(picker.value as? String, "Phosphor Tide")
        let settings = app.windows.containing(.popUpButton, identifier: themeIdentifier).firstMatch
        attach(settings, name: "Phosphor Tide settings")
        settings.buttons[XCUIIdentifierCloseWindow].click()

        let workspace = app.windows.containing(.textView, identifier: "plainsong.editor.textView").firstMatch
        XCTAssertTrue(editor.isHittable)
        XCTAssertEqual(editor.value as? String, source)
        attach(workspace, name: "Phosphor Tide workspace")
    }

    private func attach(_ window: XCUIElement, name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
