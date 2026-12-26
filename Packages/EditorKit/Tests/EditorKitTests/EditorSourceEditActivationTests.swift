import AppKit
@testable import EditorKit
import MarkdownCore
import SwiftUI
import XCTest

@MainActor
final class EditorSourceEditActivationTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testPreparedTransitionFencesEveryWriterResponse() throws {
        let stale = EditorDocumentSourceSnapshot(source: "Stale", revision: 1)
        for result in [EditorDocumentWriterEventResult.activated(stale), .synchronize(stale), .rejected(stale)] {
            let fixture = try makeFixture()
            defer { fixture.model.onWriterActivation = nil }
            fixture.model.activationResult = result
            fixture.model.onWriterActivation = {
                _ = fixture.coordinator.prepareDocumentTransition(
                    text: .constant("Other"), selection: .constant(nil),
                    documentIdentity: EditorDocumentIdentity(rawValue: "other"),
                    navigationCommand: nil, in: fixture.textView
                )
            }
            XCTAssertEqual(insert(fixture), .refused(.writerPreflightFailed))
            XCTAssertFalse(fixture.coordinator.isPreparedDocumentInstalled)
            assertUnchanged(fixture)
        }
    }

    func testRoundTripToSameBindingRetiresThePreviousActivation() throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        let original = try XCTUnwrap(coordinator.currentDocumentBindingInstallation)
        let other = EditorReplaceBatchSpikeSupport.Model(source: "Other")
        fixture.model.onWriterActivation = {
            self.install(other, in: fixture)
            XCTAssertNotEqual(coordinator.currentDocumentBindingInstallation, original)
            fixture.representable.updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
            XCTAssertEqual(coordinator.currentDocumentBindingInstallation, original)
            XCTAssertTrue(coordinator.isPreparedDocumentInstalled)
        }
        defer { fixture.model.onWriterActivation = nil }
        XCTAssertEqual(insert(fixture), .refused(.writerPreflightFailed))
        assertUnchanged(fixture)
        XCTAssertTrue(other.publications.isEmpty)
    }

    func testSettlingSourceCannotRetryOnAnotherDocument() throws {
        let fixture = try makeFixture()
        let other = EditorReplaceBatchSpikeSupport.Model(source: "Other")
        let coordinator = fixture.coordinator
        coordinator.beginSourceSynchronizationPending()
        fixture.model.activationResult = .synchronize(fixture.model.snapshot)
        fixture.model.onSourceSynchronized = {
            self.install(other, in: fixture)
        }
        defer { fixture.model.onSourceSynchronized = nil }

        fixture.textView.insertText("!", replacementRange: NSRange(location: 0, length: 0))

        XCTAssertEqual(coordinator.currentDocumentBindingInstallation?.bindingID, other.bindingID)
        XCTAssertEqual(other.writerActivations, 0)
        XCTAssertTrue(other.publications.isEmpty)
        XCTAssertTrue(fixture.model.publications.isEmpty)
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "Other")
    }

    func testSettlingSourceCannotRetryAfterReturningToTheSameBinding() throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        let original = try XCTUnwrap(coordinator.currentDocumentBindingInstallation)
        let activations = fixture.model.writerActivations
        coordinator.beginSourceSynchronizationPending()
        fixture.model.revision += 1
        fixture.model.onSourceSynchronized = {
            self.install(EditorReplaceBatchSpikeSupport.Model(source: "Other"), in: fixture)
            XCTAssertNotEqual(coordinator.currentDocumentBindingInstallation, original)
            fixture.representable.updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
            XCTAssertEqual(coordinator.currentDocumentBindingInstallation, original)
        }
        defer { fixture.model.onSourceSynchronized = nil }

        XCTAssertFalse(coordinator.preflightTextMutation(in: fixture.textView))
        XCTAssertEqual(fixture.model.writerActivations, activations)
        assertUnchanged(fixture)
    }

    func testSettlingSourceCannotRetryAfterRevocation() throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        coordinator.beginSourceSynchronizationPending()
        fixture.model.revision += 1
        fixture.model.onSourceSynchronized = { coordinator.revokeInstalledDocumentBinding(in: fixture.textView) }
        defer { fixture.model.onSourceSynchronized = nil }

        XCTAssertFalse(coordinator.preflightTextMutation(in: fixture.textView))
        XCTAssertNil(coordinator.currentDocumentBindingInstallation)
        XCTAssertTrue(fixture.model.publications.isEmpty)
    }

    func testSettlingSourceRetriesAnUnchangedInstallationAfterRekey() throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        let activations = fixture.model.writerActivations
        coordinator.beginSourceSynchronizationPending()
        fixture.model.revision += 1

        XCTAssertTrue(coordinator.preflightTextMutation(in: fixture.textView))
        XCTAssertEqual(fixture.model.writerActivations, activations + 1)
        XCTAssertFalse(coordinator.isSourceSynchronizationPending)
        assertUnchanged(fixture)
    }

    func testPreviewCommitPermissionRevokedDuringActivationStopsTheWrite() throws {
        let fixture = try makeFixture()
        let permission = Permission()
        fixture.model.onWriterActivation = { permission.allowed = false }
        let authorization = EditorReplaceAuthorization { MainActor.assumeIsolated { permission.allowed } }
        XCTAssertEqual(insert(fixture, authorization: authorization), .refused(.writerPreflightFailed))
        XCTAssertFalse(permission.allowed)
        assertUnchanged(fixture)
    }

    @MainActor
    private final class Permission {
        var allowed = true
    }

    private func install(_ other: EditorReplaceBatchSpikeSupport.Model, in fixture: Fixture) {
        MarkdownTextView(
            text: Binding(get: { other.source }, set: { other.source = $0 }),
            styledText: nil, selection: .constant(nil), showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "other"),
            documentBindingID: other.bindingID, documentSourceContract: other.makeContract()
        ).updateRepresentedTextView(fixture.scrollView, coordinator: fixture.coordinator)
    }

    private func makeFixture() throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "Hello")
        XCTAssertTrue(fixture.window.makeFirstResponder(nil))
        return fixture
    }

    private func insert(_ fixture: Fixture, authorization: EditorReplaceAuthorization = .allowed())
        -> EditorSourceEditOutcome
    {
        fixture.coordinator.performSourceEdit(
            EditorSourceEditRequest(
                documentIdentity: fixture.coordinator.currentDocumentIdentity,
                sourceRevision: fixture.model.revision, range: NSRange(location: 5, length: 0),
                expected: "", replacement: "!"
            ),
            authorization: authorization, in: fixture.textView
        )
    }

    private func assertUnchanged(_ fixture: Fixture) {
        XCTAssertEqual(fixture.model.source, "Hello")
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "Hello")
        XCTAssertEqual(fixture.coordinator.currentInstalledSourceSnapshot, fixture.model.snapshot)
        XCTAssertTrue(fixture.model.publications.isEmpty)
    }
}
