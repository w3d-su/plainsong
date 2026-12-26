import Combine
@testable import EditorKit
import Foundation
@testable import MarkdownCore
@testable import Plainsong
import XCTest

@MainActor
final class WindowWriterAdoptionAppTests: SharedRootAppTestCase {
    func testWarmAdoptionRevokesTheOldWriterBeforeTheNewInstallationExists() throws {
        let root = try makeRoot("root")
        try primary.activateFileSession(url: root.appendingPathComponent("a.md"))
        let session = primary.shownSession
        let oldBinding = primary.editorDocumentBinding(for: session)
        let old = installation(oldBinding)
        oldBinding.onLifecycle(.installed(old))
        try primary.activateFileSession(url: root.appendingPathComponent("b.md"))

        try second.activateFileSession(url: root.appendingPathComponent("a.md"))

        XCTAssertTrue(second.shownSession === session)
        XCTAssertNil(primary.editorWriterInstallations[ObjectIdentifier(session)])
        XCTAssertEqual(
            oldBinding.sourceContract.publish(publication(old, session: session, text: "stale writer")),
            .rejected(snapshot(session))
        )
        XCTAssertEqual(
            oldBinding.sourceContract.writer(.activate(old, from: snapshot(session))),
            .rejected(snapshot(session))
        )
        XCTAssertEqual(session.text, "alpha text")
    }

    func testDelayedWriterReleaseAndInstallationRevocationCannotRevokeTheAdoptedWriter() throws {
        let root = try makeRoot("root")
        try primary.activateFileSession(url: root.appendingPathComponent("a.md"))
        let session = primary.shownSession
        let oldBinding = primary.editorDocumentBinding(for: session)
        let old = installation(oldBinding)
        oldBinding.onLifecycle(.installed(old))
        try primary.activateFileSession(url: root.appendingPathComponent("b.md"))
        try second.activateFileSession(url: root.appendingPathComponent("a.md"))
        let newBinding = second.editorDocumentBinding(for: session)
        let new = installation(newBinding)
        newBinding.onLifecycle(.installed(new))
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], new)
        XCTAssertEqual(primary.liveEditorDocumentBindingInstallations(for: session).count, 2)

        XCTAssertEqual(oldBinding.sourceContract.writer(.release(old)), .releaseRejected)
        oldBinding.onLifecycle(.revoked(old))

        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], new)
        XCTAssertEqual(primary.liveEditorDocumentBindingInstallations(for: session), [new])
        XCTAssertEqual(
            newBinding.sourceContract.publish(publication(new, session: session, text: "new writer")),
            .accepted(
                EditorDocumentSourceSnapshot(source: "new writer", revision: session.version),
                sourceWasReconciled: false
            )
        )
        XCTAssertEqual(session.text, "new writer")
    }

    func testLeavingTheAdoptingWindowRestoresTheWriterStillShown() throws {
        let root = try makeRoot("root")
        try primary.activateFileSession(url: root.appendingPathComponent("a.md"))
        let session = primary.shownSession
        let oldBinding = primary.editorDocumentBinding(for: session)
        let old = installation(oldBinding)
        oldBinding.onLifecycle(.installed(old))
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], old)

        second.setCurrentDocument(session, requestingEditorFocus: false)
        XCTAssertTrue(primary.supersededEditorWriterInstallations.contains(old))
        let newBinding = second.editorDocumentBinding(for: session)
        let adopted = installation(newBinding)
        newBinding.onLifecycle(.installed(adopted))
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], adopted)

        second.setCurrentDocument(DocumentSession(), requestingEditorFocus: false)
        XCTAssertEqual(newBinding.sourceContract.writer(.release(adopted)), .released)
        XCTAssertNil(primary.editorWriterInstallations[ObjectIdentifier(session)])
        XCTAssertEqual(
            oldBinding.sourceContract.writer(.activate(old, from: snapshot(session))),
            .rejected(snapshot(session))
        )
        newBinding.onLifecycle(.revoked(adopted))

        XCTAssertFalse(primary.supersededEditorWriterInstallations.contains(old))
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], old)
        XCTAssertEqual(
            oldBinding.sourceContract.publish(publication(old, session: session, text: "still shown")),
            .accepted(
                EditorDocumentSourceSnapshot(source: "still shown", revision: session.version),
                sourceWasReconciled: false
            )
        )
        XCTAssertEqual(session.text, "still shown")
    }

    func testStaleAdopterKeepsTheEarlierWindowSupersededUntilItsSynchronizedRetry() throws {
        let root = try makeRoot("root")
        try primary.activateFileSession(url: root.appendingPathComponent("a.md"))
        let session = primary.shownSession
        let oldBinding = primary.editorDocumentBinding(for: session)
        let old = installation(oldBinding)
        oldBinding.onLifecycle(.installed(old))
        second.setCurrentDocument(session, requestingEditorFocus: false)
        let binding = second.editorDocumentBinding(for: session)
        let adopted = installation(binding)
        binding.onLifecycle(.installed(adopted))
        let stale = snapshot(session)
        _ = binding.sourceContract.publish(publication(adopted, session: session, text: "edited"))
        let current = snapshot(session)
        XCTAssertNotEqual(current.revision, stale.revision)

        XCTAssertEqual(binding.sourceContract.writer(.activate(adopted, from: stale)), .synchronize(current))
        XCTAssertNil(primary.editorWriterInstallations[ObjectIdentifier(session)])
        XCTAssertEqual(oldBinding.sourceContract.writer(.activate(old, from: current)), .rejected(current))
        XCTAssertEqual(binding.sourceContract.writer(.activate(adopted, from: current)), .activated(current))
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], adopted)
    }

    /// The writer can synchronize and retry before the Inspector's count finishes. Only the
    /// session can tell the other window about the final source when all counts stay equal.
    func testInspectorPublicationSurvivesAnAuthorizedEditFromAnotherWindow() async throws {
        let original = "---\ndate: 2026-12-23\n---\nalpha\n"
        let inspected = "---\ndate: 2026-12-24\n---\nalpha\n"
        let edited = "---\ndate: 2026-12-24\n---\nbravo\n"
        let root = try makeRoot("shared", files: ["post.md": "saved"])
        try primary.activateFileSession(url: root.appendingPathComponent("post.md"))
        let session = primary.shownSession
        session.replaceText(original)
        second.setCurrentDocument(session, requestingEditorFocus: false)
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(second.shownSession === session)
        let binding = second.editorDocumentBinding(for: session)
        let writer = installation(binding)
        binding.onLifecycle(.installed(writer))
        defer { binding.onLifecycle(.revoked(writer)) }
        await primary.completionWorkspaceTask?.value
        await second.completionWorkspaceTask?.value
        XCTAssertEqual(session.availableStatistics, TextStatistics(text: inspected))
        XCTAssertEqual(session.availableStatistics, TextStatistics(text: edited))

        var received: [EditorDocumentSourceSnapshot] = []
        var windowUpdates = 0
        let sessionProbe = session.objectWillChange.sink { received.append(binding.sourceContract.snapshot()) }
        let firstProbe = primary.objectWillChange.sink { windowUpdates += 1 }
        let secondProbe = second.objectWillChange.sink { windowUpdates += 1 }
        defer {
            sessionProbe.cancel()
            firstProbe.cancel()
            secondProbe.cancel()
        }

        // Stay on the main actor until the second count is scheduled, so the first cannot finish.
        let stale = snapshot(session)
        primary.replaceDocumentText(inspected, in: session)
        let superseded = try XCTUnwrap(session.statisticsTask)
        let current = snapshot(session)
        XCTAssertEqual(current, EditorDocumentSourceSnapshot(source: inspected, revision: stale.revision + 1))
        XCTAssertEqual(binding.sourceContract.writer(.activate(writer, from: stale)), .synchronize(current))
        XCTAssertEqual(binding.sourceContract.writer(.activate(writer, from: current)), .activated(current))
        let latest = EditorDocumentSourceSnapshot(source: edited, revision: current.revision + 1)
        XCTAssertEqual(
            binding.sourceContract.publish(publication(writer, session: session, text: edited)),
            .accepted(latest, sourceWasReconciled: false)
        )
        primary.cancelAutosave(for: session)
        let finalCount = try XCTUnwrap(session.statisticsTask)
        XCTAssertTrue(superseded.isCancelled)
        XCTAssertTrue(received.isEmpty)
        await finalCount.value
        await superseded.value
        XCTAssertEqual(received, [latest])
        XCTAssertEqual(snapshot(session), latest)
        XCTAssertEqual(session.availableStatistics, TextStatistics(text: edited))
        XCTAssertNil(session.statisticsTask)

        let next = edited.replacingOccurrences(of: "bravo", with: "delta")
        XCTAssertEqual(
            binding.sourceContract.publish(publication(writer, session: session, text: next)),
            .accepted(EditorDocumentSourceSnapshot(source: next, revision: latest.revision + 1),
                      sourceWasReconciled: false)
        )
        primary.cancelAutosave(for: session)
        let editorCount = try XCTUnwrap(session.statisticsTask)
        await editorCount.value
        await primary.completionWorkspaceTask?.value
        await second.completionWorkspaceTask?.value
        XCTAssertEqual(received, [latest], "Editor-only typing must not repeat the Inspector notification")
        XCTAssertEqual(windowUpdates, 0)
    }

    func testLateInstallFromPreviousWindowCannotAcquireWriterOnEitherSideOfAdopterInstall() throws {
        let root = try makeRoot("root")
        try primary.activateFileSession(url: root.appendingPathComponent("a.md"))
        let session = primary.shownSession
        let oldBinding = primary.editorDocumentBinding(for: session)
        try primary.activateFileSession(url: root.appendingPathComponent("b.md"))
        second.setCurrentDocument(session, requestingEditorFocus: false)
        let early = installation(oldBinding)
        oldBinding.onLifecycle(.installed(early))
        XCTAssertEqual(
            oldBinding.sourceContract.writer(.activate(early, from: snapshot(session))),
            .rejected(snapshot(session))
        )

        let binding = second.editorDocumentBinding(for: session)
        let adopted = installation(binding)
        binding.onLifecycle(.installed(adopted))
        let late = installation(oldBinding)
        oldBinding.onLifecycle(.installed(late))
        XCTAssertEqual(
            oldBinding.sourceContract.writer(.activate(late, from: snapshot(session))),
            .rejected(snapshot(session))
        )
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], adopted)
    }

    private func installation(_ binding: AppEditorDocumentBinding) -> EditorDocumentBindingInstallation {
        EditorDocumentBindingInstallation(bindingID: binding.id, installationID: EditorDocumentBindingInstallationID())
    }

    private func snapshot(_ session: DocumentSession) -> EditorDocumentSourceSnapshot {
        EditorDocumentSourceSnapshot(source: session.text, revision: session.version)
    }

    private func publication(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession, text: String
    ) -> EditorDocumentSourcePublication {
        EditorDocumentSourcePublication(installation: installation, base: snapshot(session), source: text)
    }
}
