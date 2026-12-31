import Combine
@testable import MarkdownCore
import XCTest

@MainActor
final class DocumentOpeningStatisticsTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/open.md")
    private let source = String(repeating: "一份繁體中文文件 👩🏽‍💻\r\n", count: 6000)

    func testSmallOpenHasImmediateCounts() {
        let session = DocumentSession(opening: "small", url: url, fileKind: .markdown)
        XCTAssertEqual(session.availableStatistics, TextStatistics(text: "small"))
    }

    func testLargeOpenCanRelocateBeforeCountsArrive() async throws {
        var readyCount = 0
        let session = DocumentSession(opening: source, url: url, fileKind: .markdown) { _ in readyCount += 1 }
        let task = try XCTUnwrap(session.statisticsTask)
        XCTAssertNil(session.snapshot.availableStatistics)
        XCTAssertEqual(session.text, source)
        session.relocate(to: url.deletingLastPathComponent().appendingPathComponent("moved.mdx"))
        await task.value
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(session.snapshot.availableStatistics, TextStatistics(text: source))
        XCTAssertEqual(session.fileKind, .mdx)
        XCTAssertEqual(session.version, 1)
        XCTAssertFalse(session.isDirty)
    }

    func testDeferredEditSurvivesRelocationAndDropsSupersededSource() async throws {
        let session = DocumentSession(opening: source, url: url, fileKind: .markdown)
        session.replaceText("first", refreshStatistics: false)
        session.scheduleStatisticsRefreshAfterEdit()
        let first = try XCTUnwrap(session.statisticsTask)
        session.replaceText("second newer source", refreshStatistics: false)
        session.scheduleStatisticsRefreshAfterEdit()
        let latest = try XCTUnwrap(session.statisticsTask)
        session.relocate(to: url.deletingLastPathComponent().appendingPathComponent("renamed.mdx"))
        XCTAssertTrue(first.isCancelled)
        await latest.value
        XCTAssertEqual(session.availableStatistics, TextStatistics(text: "second newer source"))
        XCTAssertNil(session.statisticsTask)
    }

    func testEditCountReportsReadyOnlyForTheEditItCounted() async throws {
        let session = DocumentSession(text: "")
        session.replaceText("甲", refreshStatistics: false)
        session.scheduleStatisticsRefreshAfterEdit { _ in XCTFail("A superseded count reported ready") }
        let first = try XCTUnwrap(session.statisticsTask)
        session.replaceText("甲乙", refreshStatistics: false)
        var readyCount = 0
        session.scheduleStatisticsRefreshAfterEdit { counted in
            XCTAssertTrue(counted === session)
            XCTAssertEqual(counted.availableStatistics, TextStatistics(text: "甲乙"))
            readyCount += 1
        }
        XCTAssertTrue(first.isCancelled)
        let latest = try XCTUnwrap(session.statisticsTask)
        await latest.value
        await first.value
        XCTAssertEqual(readyCount, 1)
        XCTAssertNil(session.statisticsTask)
    }

    func testChangedCountsPublishOnceAndDropTheSupersededCallback() async throws {
        let session = DocumentSession(text: "one", isDirty: true)
        var publications = 0
        let observation = session.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }

        session.replaceText("two", refreshStatistics: false)
        session.scheduleStatisticsRefreshAfterEdit(publishTextChange: true) { _ in
            XCTFail("A cancelled count must never run its callback")
        }
        let cancelled = try XCTUnwrap(session.statisticsTask)
        session.replaceTextFromAuthorizedEditor("two more words", refreshStatistics: false)
        var readyCount = 0
        session.scheduleStatisticsRefreshAfterEdit { counted in
            readyCount += 1
            XCTAssertEqual(counted.availableStatistics, TextStatistics(text: "two more words"))
        }
        let latest = try XCTUnwrap(session.statisticsTask)
        XCTAssertTrue(cancelled.isCancelled)
        XCTAssertEqual(publications, 0)
        await latest.value
        await cancelled.value
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(publications, 1, "The changed counts already announce the latest source")
        session.refreshStatistics()
        XCTAssertEqual(publications, 1, "No notification remains pending")
    }

    func testFullReloadSupersedesPendingTextPublicationWithEqualCounts() async throws {
        let session = DocumentSession(text: "one", isDirty: true)
        var publications = 0
        let observation = session.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }

        session.replaceText("two", refreshStatistics: false)
        session.scheduleStatisticsRefreshAfterEdit(publishTextChange: true)
        let pending = try XCTUnwrap(session.statisticsTask)
        session.reset(text: "six", url: nil, fileKind: .markdown, isDirty: true)
        XCTAssertTrue(pending.isCancelled)
        await pending.value
        XCTAssertEqual(session.text, "six")
        XCTAssertEqual(publications, 1)
        session.refreshStatistics()
        XCTAssertEqual(publications, 1)
    }

    func testResetWithSameCountsStillNotifiesDocumentObservers() {
        let session = DocumentSession(text: "abc")
        var notifications = 0
        let observation = session.objectWillChange.sink { notifications += 1 }
        defer { observation.cancel() }
        session.reset(text: "def", url: nil, fileKind: .markdown, isDirty: false)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(session.text, "def")
        XCTAssertEqual(session.version, 1)
    }

    func testImmediateEditAndSecondOpenKeepIndependentCounts() async throws {
        let first = DocumentSession(opening: source, url: url, fileKind: .markdown) { _ in
            XCTFail("The cancelled initial count reached the edited session")
        }
        let superseded = try XCTUnwrap(first.statisticsTask)
        XCTAssertNil(first.availableStatistics)
        first.replaceTextFromAuthorizedEditor("edited", refreshStatistics: false)
        first.applyStatistics(TextStatistics(text: first.text))
        var readyCount = 0
        let otherSource = String(source.reversed())
        let second = DocumentSession(opening: otherSource, url: url, fileKind: .markdown) { _ in readyCount += 1 }
        let latest = try XCTUnwrap(second.statisticsTask)
        await latest.value
        await superseded.value
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(first.availableStatistics, TextStatistics(text: "edited"))
        XCTAssertTrue(first.isDirty)
        XCTAssertEqual(second.availableStatistics, TextStatistics(text: otherSource))
        XCTAssertEqual(second.version, 0)
    }
}
