import AppKit
@testable import EditorKit
import ObjectiveC
import STTextView
import XCTest

@MainActor
final class EditorReadOnlyCompositionTests: XCTestCase {
    private typealias Images = WYSIWYGImageThumbnailGateSupport
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testDisablingInputDiscardsTheActiveContextOnceAndSurvivesSynchronousUnmark() throws {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "a🖋b")
        let view = fixture.textView
        let context = try XCTUnwrap(view.inputContext)
        let history = try XCTUnwrap(view.undoManager)
        view.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        view.insertText("B", replacementRange: NSRange(location: 3, length: 1))
        history.undo()
        XCTAssertTrue(history.canUndo)
        XCTAssertTrue(history.canRedo)
        let base = fixture.model.snapshot
        let publications = fixture.model.publications
        let activations = fixture.model.writerActivations
        let replacement = NSRange(location: 1, length: 2)
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: replacement)
        XCTAssertEqual(view.text, "Aㄓb")
        XCTAssertTrue(fixture.coordinator.hasPendingWriterLease)

        var discards = 0
        try interceptDiscard(in: context) {
            discards += 1
            XCTAssertNil(view.inputContext)
            XCTAssertTrue(view.hasMarkedText())
            view.unmarkText()
            view.insertText("注", replacementRange: .notFound)
        } perform: {
            view.isEditable = false
            view.isEditable = false
            view.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0), replacementRange: replacement)
        }

        XCTAssertEqual(discards, 1)
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.text, "A🖋b")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertEqual(fixture.model.snapshot, base)
        XCTAssertEqual(fixture.model.publications, publications)
        XCTAssertEqual(fixture.model.writerActivations, activations)
        XCTAssertFalse(fixture.coordinator.hasPendingWriterLease)
        XCTAssertTrue(history.isUndoRegistrationEnabled)
        view.isEditable = true
        history.redo()
        XCTAssertEqual(fixture.model.source, "A🖋B")
        history.undo()
        history.undo()
        XCTAssertEqual(fixture.model.source, "a🖋b")
        XCTAssertFalse(history.canUndo)
    }

    func testDisablingWithoutMarkedTextLeavesInputContextAlone() throws {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "abc")
        let view = fixture.textView
        try interceptDiscard(in: XCTUnwrap(view.inputContext)) {
            XCTFail("There is no composition to discard")
        } perform: {
            view.isEditable = false
        }
        XCTAssertNil(view.inputContext)
    }

    /// Intercept only this editor's context for one synchronous read-only transition.
    private func interceptDiscard(
        in context: NSTextInputContext, onDiscard: @escaping () -> Void, perform: () -> Void
    ) throws {
        let selector = #selector(NSTextInputContext.discardMarkedText)
        let method = try XCTUnwrap(class_getInstanceMethod(NSTextInputContext.self, selector))
        let original = method_getImplementation(method)
        let forward = unsafeBitCast(original, to: (@convention(c) (NSTextInputContext, Selector) -> Void).self)
        let replacement: @convention(block) (NSTextInputContext) -> Void = { receiver in
            if receiver === context {
                onDiscard()
            } else {
                forward(receiver, selector)
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        defer { imp_removeBlock(method_setImplementation(method, original)) }
        perform()
    }

    func testLateMarkKeepsVisibleThumbnailAndDoesNotDeferNavigation() throws {
        let fixture = try makeFixture()
        let driver = EditorReconciledPresentationTestDriver(fixture: fixture)
        defer { driver.stop() }
        driver.installInitialPresentation()
        let coordinator = fixture.coordinator
        let view = fixture.textView
        let generation = try XCTUnwrap(view.wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration)
        view.isEditable = false
        let request = try queueNavigation(in: fixture)
        defer { coordinator.cancelPendingNavigationTasks() }
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)

        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.text, Images.source)
        XCTAssertTrue(fixture.model.publications.isEmpty)
        XCTAssertEqual(view.wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration, generation)
        XCTAssertEqual(Images.imageMarker(in: view, range: Images.imageRange)?.generation, generation)
        XCTAssertEqual(driver.requestCount, 0)
        XCTAssertNil(coordinator.navigationInputDeferralTask)
        XCTAssertEqual(coordinator.navigationState.pendingRequest, request)
        XCTAssertEqual(coordinator.applyPendingNavigationIfPossible(in: view), .ready(request))
        XCTAssertEqual(view.selectedRange(), request.selection)
    }

    func testDisablingDuringCompositionRestoresThumbnailWithoutAnotherKeystroke() async throws {
        let fixture = try makeFixture()
        let driver = EditorReconciledPresentationTestDriver(fixture: fixture)
        defer { driver.stop() }
        driver.installInitialPresentation()
        let view = fixture.textView
        XCTAssertNotNil(view.wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration)
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        XCTAssertTrue(view.hasMarkedText())
        view.isEditable = false
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.text, Images.source)
        XCTAssertTrue(fixture.model.publications.isEmpty)
        XCTAssertEqual(driver.requestCount, 1)
        try await driver.releaseAndWaitForApply()
        let generation = try XCTUnwrap(view.wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration)
        XCTAssertEqual(Images.imageMarker(in: view, range: Images.imageRange)?.generation, generation)
        try Images.assertLiveAttachment(in: view, imageRange: Images.imageRange)
    }

    func testNavigationWaitingForCompositionResumesWhenInputIsDisabled() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        let view = fixture.textView
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        let request = try queueNavigation(in: fixture)
        defer { coordinator.cancelPendingNavigationTasks() }
        XCTAssertEqual(coordinator.applyPendingNavigationIfPossible(in: view), .pending(.markedText))
        XCTAssertNil(coordinator.navigationInputDeferralTask)
        view.isEditable = false
        let scheduled = try XCTUnwrap(coordinator.navigationInputDeferralTask)
        view.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
        XCTAssertFalse(scheduled.isCancelled)
        await scheduled.value
        XCTAssertEqual(coordinator.navigationState.lastHandledRequestID, request.id)
        XCTAssertEqual(view.selectedRange(), request.selection)
    }

    func testDisabledUnselectableViewKeepsNavigationUntilReenabled() async throws {
        let fixture = try makeFixture()
        let coordinator = fixture.coordinator
        let view = fixture.textView
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        let request = try queueNavigation(in: fixture)
        defer { coordinator.cancelPendingNavigationTasks() }
        view.isSelectable = false
        await coordinator.navigationInputDeferralTask?.value
        XCTAssertEqual(coordinator.navigationState.pendingRequest, request)
        XCTAssertNil(coordinator.navigationState.lastHandledRequestID)
        view.isEditable = true
        XCTAssertEqual(coordinator.applyPendingNavigationIfPossible(in: view), .ready(request))
        XCTAssertEqual(view.selectedRange(), request.selection)
    }

    private func makeFixture() throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: Images.source, enableWYSIWYG: true)
        EditorReconciledPresentationTestDriver.configureImages(in: fixture)
        return fixture
    }

    private func queueNavigation(in fixture: Fixture) throws -> EditorNavigationRequest {
        let request = try EditorNavigationRequest(
            id: 1, documentIdentity: XCTUnwrap(fixture.coordinator.currentDocumentIdentity),
            selection: NSRange(location: 2, length: 3), shouldFocusEditor: false
        )
        fixture.coordinator.observeNavigationCommand(.navigate(request))
        return request
    }
}
