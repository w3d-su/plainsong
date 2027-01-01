import Foundation
@testable import MarkdownCore
import XCTest

@MainActor
final class DocumentSessionTextTransitionTests: XCTestCase {
    func testPrecomputedTransitionAppliesWhenRevisionMatches() {
        let url = URL(fileURLWithPath: "/tmp/doc.md")
        let session = DocumentSession(text: "alpha\nbeta", url: url, fileKind: .markdown, isDirty: false)
        let transition = DocumentSessionTextTransition(
            sourceText: session.text,
            sourceRevision: session.version,
            destinationText: "alpha beta gamma"
        )
        XCTAssertTrue(transition.changesText)

        let applied = session.reset(
            precomputedTextTransition: transition,
            url: url,
            fileKind: .markdown,
            isDirty: true
        )
        XCTAssertTrue(applied)
        XCTAssertEqual(session.text, "alpha beta gamma")
        XCTAssertEqual(session.version, 1)
        XCTAssertTrue(session.isDirty)
        XCTAssertNil(session.savedText)
        XCTAssertEqual(session.availableStatistics, TextStatistics(text: "alpha beta gamma"))
    }

    func testPrecomputedTransitionRejectsStaleRevision() {
        let url = URL(fileURLWithPath: "/tmp/doc.md")
        let session = DocumentSession(text: "initial", url: url, fileKind: .markdown)
        let stale = DocumentSessionTextTransition(
            sourceText: session.text,
            sourceRevision: session.version,
            destinationText: "stale destination"
        )
        session.replaceText("edited concurrently")
        XCTAssertEqual(session.version, 1)

        let applied = session.reset(
            precomputedTextTransition: stale,
            url: url,
            fileKind: .markdown,
            isDirty: false
        )
        XCTAssertFalse(applied)
        XCTAssertEqual(session.text, "edited concurrently")
        XCTAssertEqual(session.version, 1)
    }
}
