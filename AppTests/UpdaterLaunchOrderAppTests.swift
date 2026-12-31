import AppKit
@testable import Plainsong
import XCTest

/// Sparkle's second-launch prompt is a window. Started before the launch scene had one,
/// it kept SwiftUI from opening that scene (`docs/auto-update-plan.md` §6), so the updater
/// starts only once a workspace window has attached.
@MainActor
final class UpdaterLaunchOrderAppTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        KeyWindowRouter.shared.resetForTesting()
        suiteName = "UpdaterLaunchOrder-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        for window in windows {
            window.orderOut(nil)
        }
        windows = []
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testUpdaterStartsOnceAfterTheLaunchWindowAttaches() {
        let client = FakeUpdateClient()
        let center = AppUpdateCenter.make(updatesEnabled: true) { client }
        center.startUpdaterAfterFirstWorkspaceWindow()
        XCTAssertEqual(client.startCount, 0, "creating the center must not start Sparkle")

        let owner = makePrimary()
        _ = WindowFacadeHolder(owner: owner)
        WorkspaceSceneReopener.shared.noteLaunchSettled()
        XCTAssertEqual(client.startCount, 0, "the launch scene has claimed the owner but has no window yet")

        let window = makeWindow()
        KeyWindowRouter.shared.attach(window, to: owner)
        XCTAssertEqual(client.startCount, 1)

        // SwiftUI reports the hosting window on every view update.
        KeyWindowRouter.shared.attach(window, to: owner)
        XCTAssertEqual(client.startCount, 1)

        KeyWindowRouter.shared.closeFacade(owner)
        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)
        XCTAssertEqual(client.startCount, 1, "a reopened window does not start the updater again")
    }

    func testRepeatedStartRequestsStartSparkleOnce() {
        let client = FakeUpdateClient()
        let center = AppUpdateCenter.make(updatesEnabled: true) { client }
        center.startUpdaterAfterFirstWorkspaceWindow()
        center.startUpdaterAfterFirstWorkspaceWindow()

        let owner = makePrimary()
        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)
        XCTAssertEqual(client.startCount, 1, "two requests before the window queue one start")

        // After a failed start Sparkle would show its alert again.
        center.startUpdaterAfterFirstWorkspaceWindow()
        XCTAssertEqual(client.startCount, 1, "a request after the start does not start Sparkle again")
    }

    func testRefusedAndRetiredScenesDoNotStartTheUpdater() throws {
        let client = FakeUpdateClient()
        let center = AppUpdateCenter.make(updatesEnabled: true) { client }
        center.startUpdaterAfterFirstWorkspaceWindow()

        // The launch scene claims the owner and never attaches; its wait expires.
        let owner = makePrimary()
        let retired = WindowFacadeHolder(owner: owner)
        let retiredToken = try XCTUnwrap(retired.ownerClaimToken)
        WorkspaceSceneReopener.shared.noteLaunchSettled()
        WorkspaceSceneReopener.shared.performFileCommand(openScene: {}, action: { _ in })
        WorkspaceSceneReopener.shared.expireOpeningForTesting()
        let current = WindowFacadeHolder(owner: owner)
        let currentToken = try XCTUnwrap(current.ownerClaimToken)
        XCTAssertNotEqual(currentToken, retiredToken)

        // Since D2 every scene is admitted; only a façade built to refuse file operations is not.
        let refused = owner.makeSiblingFacade(admitsFileOperations: false)
        XCTAssertFalse(WindowOpenAdmission.admits(refused.windowState))
        KeyWindowRouter.shared.attach(makeWindow(), to: refused)
        XCTAssertEqual(client.startCount, 0, "a refused façade closes itself and is no launch window")

        KeyWindowRouter.shared.attach(makeWindow(), to: owner, ownerClaimToken: retiredToken)
        XCTAssertEqual(client.startCount, 0, "the expired scene's late window is closed")

        KeyWindowRouter.shared.attach(makeWindow(), to: owner, ownerClaimToken: currentToken)
        XCTAssertEqual(client.startCount, 1, "the admitted retry is the first workspace window")
    }

    func testDisabledCenterCreatesAndStartsNothingAtLaunch() {
        let constructedBefore = SparkleUpdateClient.constructedCount
        var made = 0
        let center = AppUpdateCenter.make(updatesEnabled: false) {
            made += 1
            return FakeUpdateClient()
        }
        center.startUpdaterAfterFirstWorkspaceWindow()

        let owner = makePrimary()
        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)
        XCTAssertEqual(made, 0)
        XCTAssertEqual(SparkleUpdateClient.constructedCount, constructedBefore)
    }

    func testStartRequestedAfterAWindowAttachedRunsAtOnce() {
        let owner = makePrimary()
        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)

        let client = FakeUpdateClient()
        let center = AppUpdateCenter.make(updatesEnabled: true) { client }
        center.startUpdaterAfterFirstWorkspaceWindow()
        XCTAssertEqual(client.startCount, 1)
    }

    private func makePrimary() -> AppState {
        AppState(shouldRestoreLastOpenedFile: false, userDefaults: defaults)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        windows.append(window)
        return window
    }
}
