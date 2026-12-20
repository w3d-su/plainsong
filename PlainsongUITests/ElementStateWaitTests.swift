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

    func testMissingElementDoesNotReadStateOrStartThePredicateWait() {
        let element = Element()
        XCTAssertEqual(element.waitForState(ready, timeout: 10), .missing)
        XCTAssertEqual(element.timeouts, [10])
    }
}
