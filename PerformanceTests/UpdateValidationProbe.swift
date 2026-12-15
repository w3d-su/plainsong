#if PLAINSONG_UPDATE_VALIDATION
    import Darwin
    @testable import Plainsong
    import XCTest

    @MainActor
    final class UpdateValidationSmokeTests: XCTestCase {
        func testBackgroundRequest() async throws {
            let probe = try await UpdateValidationProbe.begin()
            try await Task.sleep(for: .milliseconds(100))
            probe.finish("smoke", values: [])
        }
    }

    @MainActor
    struct UpdateValidationProbe {
        private let arm: String
        private let start: UInt64

        static func begin() async throws -> Self {
            let environment = ProcessInfo.processInfo.environment
            let arm = try XCTUnwrap(environment["PLAINSONG_UPDATE_ARM"])
            let run = try XCTUnwrap(environment["PLAINSONG_UPDATE_RUN"])
            XCTAssertEqual(Bundle.main.bundleIdentifier, "app.plainsong.editor.updategate-\(run)")
            XCTAssertTrue(["A", "B"].contains(arm))
            XCTAssertEqual(PlainsongUpdateConfiguration.isEnabled(in: .main), arm == "B")
            if arm == "B" {
                for _ in 0 ..< 100 {
                    if SparkleUpdateClient.validationCheckInProgress { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(SparkleUpdateClient.constructedCount, arm == "B" ? 1 : 0)
            XCTAssertEqual(SparkleUpdateClient.validationCheckInProgress, arm == "B")
            return Self(arm: arm, start: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        }

        func finish(_ workload: String, values: [Double]) {
            let end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            XCTAssertEqual(SparkleUpdateClient.validationCheckInProgress, arm == "B")
            let samples = values.map { String($0) }.joined(separator: ",")
            print("U-G8 \(arm) \(workload) pid=\(getpid()) start=\(start) end=\(end) values=\(samples)")
        }
    }
#endif
