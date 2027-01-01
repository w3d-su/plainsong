import Foundation
import MarkdownCore
import WorkspaceCore
@testable import WorkspaceKitIOS
import XCTest

/// Targeted regression suite verifying Document/Recovery/Cloud fixes (IOS6–IOS8, IOS10–IOS11, IOS13–IOS16).
@MainActor
final class IOSDocumentOverhaulRegressionTests: XCTestCase {
    // MARK: - IOS6 & IOS7: FlushGate & awaitReady cancellation; non-cancelled waiter survives cancelled opener

    func testBackgroundFlushExitsPromptlyOnTaskCancellation() async throws {
        let timing = IOSDocumentTiming(
            autosaveDelayNanoseconds: 60_000_000_000, backgroundFlushNanoseconds: 30_000_000_000
        )
        let harness = DocumentIOHarness(timing: timing)
        let handle = try await harness.openNote(text: "base")
        handle.session.replaceText("dirty draft")
        let port = try XCTUnwrap(harness.port(for: handle))
        port.blocksSaves = true
        let started = ContinuousClock.now
        let task = Task { await harness.store.flushForBackground() }
        await waitUntil { port.parked == 1 }
        task.cancel()
        let outcomes = await task.value
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        guard case .recovered = outcomes.first else { return XCTFail("Expected .recovered, got \(outcomes)") }
        port.releaseOne()
    }

    func testCancelledCoalescedWaiterDoesNotHangAndCancelledOpenerLetsWaiterSucceed() async throws {
        let harness = DocumentIOHarness()
        harness.ports.blockOpen = true
        let loc = harness.location(relativePath: "Note.md", generation: 1)
        let lease1 = harness.directoryLease(generation: 1)
        let lease2 = harness.directoryLease(generation: 1)
        let opener = Task { try await harness.store.open(loc, lease: lease1) }
        await waitUntil { harness.ports.created.first?.parked == 1 }
        let waiter = Task { try await harness.store.open(loc, lease: lease2) }
        await waitUntil { harness.store.byIdentity.values.first?.openWaiters.count == 1 }

        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("Cancelled waiter must throw CancellationError")
        } catch is CancellationError {}
        XCTAssertTrue(harness.store.byIdentity.values.first?.coalescedLeases.isEmpty == true)

        let lease3 = harness.directoryLease(generation: 1)
        let survivingWaiter = Task { try await harness.store.open(loc, lease: lease3) }
        await waitUntil { harness.store.byIdentity.values.first?.openWaiters.count == 1 }
        harness.ports.blockOpen = false
        opener.cancel()
        harness.ports.created[0].releaseOne()
        do {
            _ = try await opener.value
            XCTFail("Cancelled opener must throw CancellationError")
        } catch is CancellationError {}
        let handle = try await survivingWaiter.value
        XCTAssertEqual(handle.session.text, "original")
    }

    // MARK: - IOS8: Failed persistRecovery does not corrupt checkpoint pointer

    func testFailedPersistRecoveryPreservesPriorDurableCheckpoint() async throws {
        let recovery = ScriptedRecovery()
        let harness = DocumentIOHarness(recovery: recovery)
        let handle = try await harness.openNote(text: "base")
        let entry = try XCTUnwrap(harness.store.byIdentity[handle.identity])
        handle.session.replaceText("v1")
        let firstReceipt = try await harness.store.persistRecovery(entry, reason: .backgroundDeadline)
        XCTAssertEqual(entry.checkpoint?.recordID, firstReceipt.recordID)

        handle.session.replaceText("v2")
        await recovery.setFailNext(true)
        do {
            _ = try await harness.store.persistRecovery(entry, reason: .backgroundDeadline)
            XCTFail("Expected recoveryFailed")
        } catch {}
        XCTAssertEqual(entry.checkpoint?.recordID, firstReceipt.recordID, "Prior durable checkpoint must stay intact")
    }

    // MARK: - IOS10: Live read-only notice during open() is not overwritten

    func testReadOnlyNoticeDuringOpenIsPreserved() async throws {
        let harness = DocumentIOHarness()
        harness.ports.canWrite = true
        harness.ports.blockOpen = true
        let opening = Task { try await harness.openNote(text: "hello") }
        await waitUntil { harness.ports.created.first?.parked == 1 }
        let port = try XCTUnwrap(harness.ports.created.first)
        port.emit(.writePermissionChanged(false))
        port.releaseOne()
        let handle = try await opening.value
        XCTAssertEqual(harness.store.state(for: handle.identity)?.canWrite, false)
    }

    /// The notice is newer than the result of the open, which was still being decoded.
    func testWritableNoticeWhileTheOpenedTextIsDecodedIsKept() async throws {
        let harness = DocumentIOHarness()
        harness.ports.blockOpen = true
        let opening = Task { try await harness.openNote(text: "hello") }
        await waitUntil { harness.ports.created.first?.parked == 1 }
        let port = try XCTUnwrap(harness.ports.created.first)
        port.canWrite = false
        port.noticeAfterOpen = .writePermissionChanged(true)
        port.releaseOne()
        let handle = try await opening.value
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertTrue(port.canWrite)
        XCTAssertEqual(harness.store.state(for: handle.identity)?.canWrite, true)
    }

    func testReadOnlyNoticeWhileARetainedDraftIsDecodedIsKept() async throws {
        let (harness, handle, port) = try await openLargeNoteEditedDuringClose()
        port.noticeAfterOpen = .writePermissionChanged(false)
        guard case .retained = try await harness.store.close(handle.identity) else {
            return XCTFail("An edit during the provider close must keep the draft")
        }
        XCTAssertEqual(port.openCalls, 2)
        XCTAssertFalse(port.canWrite)
        guard case .ready(canWrite: false, _) = harness.store.state(for: handle.identity) else {
            return XCTFail("The document must stay open and read-only")
        }
    }

    func testAccessEndingWhileARetainedDraftIsDecodedFencesTheDocument() async throws {
        let (harness, handle, port) = try await openLargeNoteEditedDuringClose()
        let entry = try XCTUnwrap(harness.store.byIdentity[handle.identity])
        port.afterOpen = { entry.lease.release() }
        guard case .retained = try await harness.store.close(handle.identity) else {
            return XCTFail("An edit during the provider close must keep the draft")
        }
        XCTAssertEqual(port.openCalls, 2)
        XCTAssertFalse(entry.allowsProviderWrite)
        guard case .unavailable(_, .documentChanged) = harness.store.state(for: handle.identity) else {
            return XCTFail("Ended access must fence the document")
        }
    }

    /// Large enough that the store decodes the reopened bytes in a detached task.
    private func openLargeNoteEditedDuringClose() async throws
        -> (DocumentIOHarness, IOSDocumentHandle, ScriptedFilePort)
    {
        let harness = DocumentIOHarness()
        let text = String(repeating: "a", count: IOSUIDocumentStore.offMainDecodeThreshold)
        let handle = try await harness.openNote(text: text)
        let port = try XCTUnwrap(harness.port(for: handle))
        port.closeGate = { handle.session.replaceText("edited while closing") }
        return (harness, handle, port)
    }

    // MARK: - IOS13: Uppercase UUID recovery file rejected on case-insensitive & case-sensitive APFS

    func testRecoveryStoreRejectsUppercaseUUIDFilenameOnCaseInsensitiveAPFS() async throws {
        let dir = try makeTempDir("ios13-casing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IOSDocumentRecoveryStore(directory: dir)
        let recordID = UUID()
        let record = IOSRecoveryRecord(
            recordID: recordID, operationID: UUID(), documentID: UUID(), revisionVersion: 1,
            workspaceID: UUID(), accessGeneration: 1, resourceID: nil,
            relativePathUTF8: Data("Note.md".utf8), fileURLPath: "/Note.md",
            source: "draft", baseline: "base", reason: .externalConflict
        )
        let upperURL = dir.appendingPathComponent("\(recordID.uuidString.uppercased()).recovery.json")
        let lowerURL = dir.appendingPathComponent("\(recordID.uuidString.lowercased()).recovery.json")
        try JSONEncoder().encode(record).write(to: upperURL)
        let isCaseInsensitive = FileManager.default.fileExists(atPath: lowerURL.path)
        let listed = await store.list()
        XCTAssertTrue(listed.records.isEmpty)
        XCTAssertEqual(listed.corruptNames, [upperURL.lastPathComponent])
        do {
            _ = try await store.load(recordID)
            XCTFail("Uppercase UUID filename must be rejected")
        } catch let err as IOSRecoveryDiscardError {
            XCTAssertEqual(
                err, isCaseInsensitive ? .corrupt : .missing,
                "dir=\(dir.path) isCaseInsensitive=\(isCaseInsensitive)"
            )
        }
    }

    // MARK: - IOS16: Ordered observers and saveCopy

    func testOrderedObserversAndSaveCopyWithConcurrentEdit() async throws {
        let harness = DocumentIOHarness()
        var order: [Int] = []
        let obs1 = harness.store.observe { _ in order.append(1) }
        let obs2 = harness.store.observe { _ in order.append(2) }
        let obs3 = harness.store.observe { _ in order.append(3) }
        defer { obs1.cancel(); obs2.cancel(); obs3.cancel() }
        let handle = try await harness.openNote(text: "base")
        XCTAssertTrue(order.starts(with: [1, 2, 3]))

        let dest = harness.location(relativePath: "Copy.md", generation: 1, resourceID: nil)
        let lease = harness.directoryLease(generation: 1)
        await harness.coordinator.setBytes(Data("x".utf8))
        let ack = try await harness.store.saveCopy(handle.identity, destination: dest, lease: lease)
        XCTAssertEqual(ack.savedText, "base")
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
