import XCTest

/// Only for positive state checks on elements that must exist. Absence and focus
/// transitions have their own synchronization in the acceptance tests.
@MainActor
protocol WaitableElement: AnyObject {
    var exists: Bool { get }
    func waitForExistence(timeout: TimeInterval) -> Bool
}

enum ElementStateResult: Equatable {
    case matched
    case missing
    case failed(XCTWaiter.Result)
}

extension WaitableElement {
    func waitForState(_ condition: NSPredicate, timeout: TimeInterval) -> ElementStateResult {
        // Avoid two initial polling delays when the requested state is already visible.
        // Never read accessibility attributes from an element that isn't there yet.
        if exists, condition.evaluate(with: self) {
            return .matched
        }
        guard waitForExistence(timeout: timeout) else { return .missing }
        let expectation = XCTNSPredicateExpectation(predicate: condition, object: self)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        return result == .completed ? .matched : .failed(result)
    }

    func stateDiagnostic(for result: ElementStateResult, actualState: (() -> String)?) -> String {
        guard case .failed = result, let actualState, exists else { return "" }
        return ", actual: \(actualState())"
    }
}

extension XCUIElement: WaitableElement {
    @MainActor
    func assertState(
        _ condition: NSPredicate,
        timeout: TimeInterval,
        description: String,
        actualState: (() -> String)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let result = waitForState(condition, timeout: timeout)
        let diagnostic = stateDiagnostic(for: result, actualState: actualState)
        XCTAssertEqual(
            result,
            .matched,
            "Expected \(description) to satisfy \(condition.predicateFormat)\(diagnostic)",
            file: file,
            line: line
        )
    }
}
