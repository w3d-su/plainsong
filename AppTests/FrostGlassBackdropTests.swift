@testable import Plainsong
import XCTest

@MainActor
final class FrostGlassBackdropTests: XCTestCase {
    func testAnimationPausesForUserPreferenceAndSystemConditions() {
        XCTAssertFalse(FrostGlassBackdropNSView.shouldPauseAnimation(
            isAnimationEnabled: true,
            reducesMotion: false,
            increasesContrast: false,
            isLowPowerModeEnabled: false,
            isWindowVisible: true
        ))

        XCTAssertTrue(FrostGlassBackdropNSView.shouldPauseAnimation(
            isAnimationEnabled: false,
            reducesMotion: false,
            increasesContrast: false,
            isLowPowerModeEnabled: false,
            isWindowVisible: true
        ))
        XCTAssertTrue(FrostGlassBackdropNSView.shouldPauseAnimation(
            isAnimationEnabled: true,
            reducesMotion: true,
            increasesContrast: false,
            isLowPowerModeEnabled: false,
            isWindowVisible: true
        ))
        XCTAssertTrue(FrostGlassBackdropNSView.shouldPauseAnimation(
            isAnimationEnabled: true,
            reducesMotion: false,
            increasesContrast: true,
            isLowPowerModeEnabled: false,
            isWindowVisible: true
        ))
        XCTAssertTrue(FrostGlassBackdropNSView.shouldPauseAnimation(
            isAnimationEnabled: true,
            reducesMotion: false,
            increasesContrast: false,
            isLowPowerModeEnabled: true,
            isWindowVisible: true
        ))
        XCTAssertTrue(FrostGlassBackdropNSView.shouldPauseAnimation(
            isAnimationEnabled: true,
            reducesMotion: false,
            increasesContrast: false,
            isLowPowerModeEnabled: false,
            isWindowVisible: false
        ))
    }

    func testEnvironmentObserversKeepTheirNotificationCenters() {
        let view = FrostGlassBackdropNSView(isAnimationEnabled: true)
        defer { view.removeFromSuperview() }

        XCTAssertEqual(view.observations.count, 4)
        XCTAssertEqual(
            view.observations.map(\.center),
            [
                NSWorkspace.shared.notificationCenter,
                NotificationCenter.default,
                NotificationCenter.default,
                NotificationCenter.default
            ]
        )
    }
}
