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
            MarkdownTextView(
                text: Binding(get: { other.source }, set: { other.source = $0 }),
                styledText: nil, selection: .constant(nil), showsLineNumbers: false,
                documentIdentity: EditorDocumentIdentity(rawValue: "other"),
                documentBindingID: other.bindingID, documentSourceContract: other.makeContract()
            ).updateRepresentedTextView(fixture.scrollView, coordinator: coordinator)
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
