import Foundation
import MarkdownCore
@testable import WorkspaceKitIOS
import XCTest

@MainActor
final class IOSDocumentBackgroundFlushTests: XCTestCase {
    func testSlowSaveDoesNotDelayRecoveryOfAnotherDirtyDocument() async throws {
        let timing = IOSDocumentTiming(
            autosaveDelayNanoseconds: 60_000_000_000,
            backgroundFlushNanoseconds: 30_000_000_000
        )
        let harness = DocumentIOHarness(timing: timing)
        let first = try await harness.openNote(text: "a", relativePath: "A.md", resourceID: Data("a".utf8))
        let second = try await harness.openNote(text: "b", relativePath: "B.md", resourceID: Data("b".utf8))
        let ports = try [XCTUnwrap(harness.port(for: first)), XCTUnwrap(harness.port(for: second))]
        ports.forEach { $0.blocksSaves = true }
        first.session.replaceText("draft a")
        second.session.replaceText("draft b")

        let flush = Task { await harness.store.flushForBackground() }
        // Both recovery records exist while both provider saves are still parked.
        await waitUntil {
            let sources = await Set(harness.recovery.list().records.map(\.source))
            return sources == ["draft a", "draft b"] && ports.allSatisfy { $0.parked == 1 }
        }
        XCTAssertTrue(ports.allSatisfy(\.written.isEmpty))
        ports.forEach { $0.releaseOne() }
        let outcomes = await flush.value
        XCTAssertEqual(outcomes.count, 2)
        for outcome in outcomes {
            guard case .saved = outcome else { return XCTFail("expected a confirmed save, got \(outcome)") }
        }
    }
}

extension IOSDocumentBackgroundFlushTests {
    func testLaterSaveRemovesTheCheckpointOfATimedOutBackgroundFlush() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = DocumentIOHarness(recovery: IOSDocumentRecoveryStore(directory: directory))
        let handle = try await harness.openNote(text: "baseline")
        let port = try XCTUnwrap(harness.port(for: handle))
        handle.session.replaceText("first draft")
        port.blocksSaves = true
        let outcomes = await harness.store.flushForBackground()
        guard case .recovered = outcomes.first else { return XCTFail("expected a timed-out flush") }
        await waitUntil { port.parked >= 1 }
        // Edited before the parked save lands: the session is then dirty past that save's
        // version, so the equal-version discard cannot remove the checkpoint first.
        handle.session.replaceText("second draft")
        port.blocksSaves = false
        port.releaseOne()
        await waitUntil { port.written.count == 1 }

        _ = try await harness.store.save(handle.identity)
        let list = await harness.store.recoveryList()
        XCTAssertTrue(list.records.isEmpty, "the older checkpoint stayed on disk")
    }

    func testOverlappingFlushesOfOneRevisionShareOneRecord() async throws {
        let harness = DocumentIOHarness()
        let handle = try await harness.openNote(text: "baseline")
        let port = try XCTUnwrap(harness.port(for: handle))
        port.blocksSaves = true
        handle.session.replaceText("draft")
        async let first = harness.store.flushForBackground()
        async let second = harness.store.flushForBackground()
        _ = await (first, second)
        let sources = await harness.store.recoveryList().records.map(\.source)
        XCTAssertEqual(sources, ["draft"])
    }

    func testFlushAfterAnOlderSaveLandsReusesTheRecordOfItsRevision() async throws {
        let harness = DocumentIOHarness()
        let handle = try await harness.openNote(text: "base")
        let port = try XCTUnwrap(harness.port(for: handle))
        port.blocksSaves = true
        handle.session.replaceText("one")
        let olderSave = Task { try await harness.store.save(handle.identity) }
        await waitUntil { port.parked == 1 }
        handle.session.replaceText("two")
        _ = await harness.store.flushForBackground()
        port.releaseOne()
        await waitUntil { port.parked == 2 }
        _ = await harness.store.flushForBackground()
        let flushed = await harness.store.recoveryList().records.map(\.source)
        XCTAssertEqual(flushed, ["two"])

        port.blocksSaves = false
        port.releaseOne()
        _ = try await olderSave.value
        _ = try await harness.store.save(handle.identity)
        let left = await harness.store.recoveryList().records.map(\.source)
        XCTAssertEqual(left, [])
    }

    func testConflictKeepsOneDraftOfARevisionThroughFlushOlderSaveAndClose() async throws {
        let harness = DocumentIOHarness()
        let handle = try await harness.openNote(text: "base")
        let port = try XCTUnwrap(harness.port(for: handle))
        let entry = try XCTUnwrap(harness.store.byIdentity[handle.identity])
        port.blocksSaves = true
        handle.session.replaceText("one")
        let olderSave = Task { try await harness.store.save(handle.identity) }
        await waitUntil { port.parked == 1 }
        handle.session.replaceText("two")
        // Both tasks are queued before either runs, so the flush starts while the draft is being written.
        let conflict = Task { await harness.store.beginConflict(entry, reason: .externalConflict, allowRetry: true) }
        let flush = Task { await harness.store.flush(entry) }
        await conflict.value
        _ = await flush.value
        let flushed = await harness.store.recoveryList().records.map(\.source)
        XCTAssertEqual(flushed, ["two"])

        port.releaseOne()
        _ = try await olderSave.value
        XCTAssertEqual(entry.lastPersistedText, "one")
        _ = try await harness.store.close(handle.identity)
        let retained = await harness.store.recoveryList().records.map(\.source)
        XCTAssertEqual(retained, ["two"])
    }

    func testCheckpointStaysKnownWhenAnOverlappingWriteOfItFails() async throws {
        for (hasOlderCheckpoint, failsFirst) in [(false, true), (false, false), (true, true), (true, false)] {
            let recovery = ScriptedRecovery()
            let harness = DocumentIOHarness(recovery: recovery)
            let handle = try await harness.openNote(text: "base")
            let entry = try XCTUnwrap(harness.store.byIdentity[handle.identity])
            if hasOlderCheckpoint {
                handle.session.replaceText("one")
                _ = try await harness.store.persistRecovery(entry, reason: .backgroundDeadline)
            }
            handle.session.replaceText("two")
            recovery.setParksWrites(true)
            let failing = Task { try await harness.store.persistRecovery(entry, reason: .backgroundDeadline) }
            await waitUntil { recovery.parkedWrites == 1 }
            let writing = Task { try await harness.store.persistRecovery(entry, reason: .backgroundDeadline) }
            await waitUntil { recovery.parkedWrites == 2 }
            if failsFirst {
                recovery.releaseWrite(0, fails: true)
                _ = await failing.result
                recovery.releaseWrite(0, fails: false)
                _ = await writing.result
            } else {
                recovery.releaseWrite(1, fails: false)
                _ = await writing.result
                recovery.releaseWrite(0, fails: true)
                _ = await failing.result
            }
            let scenario = "older checkpoint: \(hasOlderCheckpoint), fails first: \(failsFirst)"
            XCTAssertEqual(entry.checkpoint?.source, "two", scenario)

            _ = try await harness.store.save(handle.identity)
            let left = await harness.store.recoveryList().records.map(\.source)
            XCTAssertEqual(left, [], scenario)
        }
    }

    func testFlushWritesTheRecordAgainWhenItsFileIsGone() async throws {
        let harness = DocumentIOHarness()
        let handle = try await harness.openNote(text: "baseline")
        let port = try XCTUnwrap(harness.port(for: handle))
        handle.session.replaceText("draft")
        port.failNextSave = true
        _ = await harness.store.flushForBackground()
        let listed = await harness.store.recoveryList().records
        let record = try XCTUnwrap(listed.first)
        try await harness.store.discardRecovery(
            recordID: record.recordID, persistedText: "draft", liveText: "draft", liveVersion: record.revisionVersion
        )

        port.failNextSave = true
        let outcomes = await harness.store.flushForBackground()
        guard case .recovered = outcomes.first else { return XCTFail("expected a recovery record, got \(outcomes)") }
        let sources = await harness.store.recoveryList().records.map(\.source)
        XCTAssertEqual(sources, ["draft"])
    }

    func testNewerCheckpointReplacesTheOlderOneOnDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let harness = DocumentIOHarness(recovery: IOSDocumentRecoveryStore(directory: directory))
        let handle = try await harness.openNote(text: "baseline")
        let port = try XCTUnwrap(harness.port(for: handle))
        port.blocksSaves = true
        handle.session.replaceText("first draft")
        _ = await harness.store.flushForBackground()
        handle.session.replaceText("second draft")
        _ = await harness.store.flushForBackground()
        let list = await harness.store.recoveryList()
        XCTAssertEqual(list.records.map(\.source), ["second draft"])
    }
}
