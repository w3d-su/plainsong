import XCTest

@MainActor
final class ElementStateWaitTests: XCTestCase {
    private final class Element: NSObject, WaitableElement {
        var exists = false
        var state = "loading"
        var timeouts: [TimeInterval] = []
        var onWait: ((Element) -> Void)?

        @objc var value: String {
            XCTAssertTrue(exists, "Do not query a missing element")
            return state
        }

        func waitForExistence(timeout: TimeInterval) -> Bool {
            timeouts.append(timeout)
            onWait?(self)
            return exists
        }
    }

    private let ready = NSPredicate(format: "value == %@", "ready")

    func testMatchingElementDoesNotStartAWait() {
        let element = Element()
        element.exists = true
        element.state = "ready"
        XCTAssertEqual(element.waitForState(ready, timeout: 5), .matched)
        XCTAssertTrue(element.timeouts.isEmpty)
    }

    func testMissingElementCanAppearWithTheRequestedState() {
        let element = Element()
        element.onWait = {
            $0.exists = true
            $0.state = "ready"
        }
        XCTAssertEqual(element.waitForState(ready, timeout: 5), .matched)
        XCTAssertEqual(element.timeouts, [5])
    }

    func testExistingElementCanChangeFromAnOldValue() {
        let element = Element()
        element.exists = true
        // The element is still loading when the existence check returns.
        element.onWait = { visible in
            DispatchQueue.main.async { visible.state = "ready" }
        }
        XCTAssertEqual(element.waitForState(ready, timeout: 10), .matched)
        XCTAssertEqual(element.timeouts, [10])
    }

    func testExistenceAloneDoesNotSatisfyTheCondition() {
        let element = Element()
        element.exists = true
        XCTAssertEqual(element.waitForState(ready, timeout: 0.05), .failed(.timedOut))
    }

    func testTimeoutReportsTheCurrentStateOnce() {
        let element = Element()
        element.exists = true
        element.state = "reducer 3 activate"
        var reads = 0
        let diagnostic = element.stateDiagnostic(for: .failed(.timedOut)) {
            reads += 1
            return element.value
        }
        XCTAssertEqual(diagnostic, ", actual: reducer 3 activate")
        XCTAssertEqual(reads, 1)
    }

    func testDiagnosticsSkipMatchedMissingAndDisappearedElements() {
        let element = Element()
        let unexpectedRead = {
            XCTFail("Unexpected accessibility read")
            return ""
        }
        element.exists = true
        XCTAssertEqual(element.stateDiagnostic(for: .matched, actualState: unexpectedRead), "")
        XCTAssertEqual(element.stateDiagnostic(for: .missing, actualState: unexpectedRead), "")
        XCTAssertEqual(element.stateDiagnostic(for: .failed(.timedOut), actualState: nil), "")
        element.exists = false
        XCTAssertEqual(element.stateDiagnostic(for: .failed(.timedOut), actualState: unexpectedRead), "")
    }

    func testMissingElementDoesNotReadStateOrStartThePredicateWait() {
        let element = Element()
        XCTAssertEqual(element.waitForState(ready, timeout: 10), .missing)
        XCTAssertEqual(element.timeouts, [10])
    }
}
