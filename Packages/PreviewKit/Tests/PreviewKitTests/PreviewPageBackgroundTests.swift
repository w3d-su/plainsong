#if os(macOS)
    import Foundation
    @testable import PreviewKit
    import XCTest

    /// The transparent page base the App's ASCII Glass theme asks for. WebKit did not paint a
    /// page whose base was turned off before it loaded, so the controller holds the request
    /// until `ready` and hides the web view meanwhile.
    @MainActor
    final class PreviewPageBackgroundTests: XCTestCase {
        func testANewControllerDrawsItsPageBaseAndIsShown() {
            let harness = RenderDispatchHarness(testCase: self)
            XCTAssertTrue(harness.controller.drawsPageBackground)
            XCTAssertTrue(harness.controller.isPageShown)

            harness.markReady()
            XCTAssertTrue(harness.controller.drawsPageBackground, "Ready alone changes nothing")
            XCTAssertTrue(harness.controller.isPageShown)
        }

        func testTurningTheBaseOffBeforeReadyWaitsForReadyAndHidesTheLoadingPage() {
            let harness = RenderDispatchHarness(testCase: self)
            harness.controller.setDrawsPageBackground(false)
            XCTAssertTrue(harness.controller.drawsPageBackground, "WebKit keeps its base while the page loads")
            XCTAssertFalse(harness.controller.isPageShown, "The loading page must not flash its base")

            harness.markReady()
            XCTAssertFalse(harness.controller.drawsPageBackground)
            XCTAssertTrue(harness.controller.isPageShown)
        }

        func testAReadyPageChangesItsBaseAtOnce() {
            let harness = RenderDispatchHarness(testCase: self)
            harness.markReady()

            harness.controller.setDrawsPageBackground(false)
            XCTAssertFalse(harness.controller.drawsPageBackground)
            XCTAssertTrue(harness.controller.isPageShown)

            harness.controller.setDrawsPageBackground(true)
            XCTAssertTrue(harness.controller.drawsPageBackground)
            XCTAssertTrue(harness.controller.isPageShown)
        }

        func testTurningTheBaseBackOnBeforeReadyShowsThePage() {
            let harness = RenderDispatchHarness(testCase: self)
            harness.controller.setDrawsPageBackground(false)
            harness.controller.setDrawsPageBackground(true)
            XCTAssertTrue(harness.controller.isPageShown)

            harness.markReady()
            XCTAssertTrue(harness.controller.drawsPageBackground)
        }

        func testAPageReloadedAfterTerminationWaitsForReadyAgain() {
            let harness = RenderDispatchHarness(testCase: self, recoversFromWebContentTermination: true)
            harness.markReady()
            harness.controller.setDrawsPageBackground(false)
            XCTAssertFalse(harness.controller.drawsPageBackground)

            harness.controller.webViewWebContentProcessDidTerminate(harness.controller.webView)
            XCTAssertFalse(harness.controller.isReady)
            XCTAssertTrue(harness.controller.drawsPageBackground)
            XCTAssertFalse(harness.controller.isPageShown)

            harness.markReady()
            XCTAssertFalse(harness.controller.drawsPageBackground)
            XCTAssertTrue(harness.controller.isPageShown)
        }
    }
#endif
