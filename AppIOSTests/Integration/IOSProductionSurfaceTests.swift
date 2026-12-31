import EditorKitIOS
import Foundation
import MarkdownCore
@testable import PlainsongIOS
import PreviewKit
import UIKit
import UniformTypeIdentifiers
import WorkspaceKitIOS
import XCTest

@MainActor
final class IOSProductionSurfaceTests: XCTestCase {
    func testFileAndDirectoryPickersNeverMixAuthority() {
        let file = IOSProductionPickerRequest(scope: .singleFile)
        let directory = IOSProductionPickerRequest(scope: .directory)
        XCTAssertFalse(file.contentTypes.contains(.folder))
        XCTAssertEqual(directory.contentTypes, [.folder])
        XCTAssertNotEqual(file.id, directory.id)
    }

    func testPickerDelegateDeliversOnlyOneTerminalResult() {
        var deliveries: [[URL]] = []
        let coordinator = IOSProductionDocumentPicker.Coordinator { deliveries.append($0) }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.plainText], asCopy: false)
        let selected = URL(fileURLWithPath: "/tmp/selected.md")
        coordinator.documentPicker(picker, didPickDocumentsAt: [selected])
        coordinator.documentPickerWasCancelled(picker)
        coordinator.documentPicker(picker, didPickDocumentsAt: [selected])
        XCTAssertEqual(deliveries, [[selected]])
    }

    func testCancelledPickerDoesNotOpenOrNavigate() throws {
        var opened = false
        let harness = try makeHarness { _, _ in opened = true }
        harness.runtime.requestPicker(scope: .singleFile)
        let request = try XCTUnwrap(harness.runtime.pickerRequest)
        XCTAssertNil(harness.runtime.completePicker(request, urls: []))
        XCTAssertFalse(opened)
        XCTAssertFalse(harness.runtime.isOpening)
        XCTAssertTrue(harness.runtime.scene.navigationPath.isEmpty)
        XCTAssertTrue(harness.facade.openedURLs.isEmpty)
    }

    func testStalePickerCompletionCannotOpenTheNextIssuance() throws {
        var opened = false
        let harness = try makeHarness { _, _ in opened = true }
        harness.runtime.requestPicker(scope: .singleFile)
        let old = try XCTUnwrap(harness.runtime.pickerRequest)
        _ = harness.runtime.completePicker(old, urls: [])
        harness.runtime.requestPicker(scope: .directory)
        let current = try XCTUnwrap(harness.runtime.pickerRequest)
        XCTAssertNil(harness.runtime.completePicker(old, urls: [URL(fileURLWithPath: "/tmp/old.md")]))
        XCTAssertEqual(harness.runtime.pickerRequest?.id, current.id)
        XCTAssertFalse(opened)
    }

    func testFileNavigationFollowsSuccessfulExplicitOpen() async throws {
        var facade: FakeSceneFacade?
        var runtime: IOSProductionRuntime?
        let harness = try makeHarness { _, scope in
            XCTAssertEqual(scope, .singleFile)
            XCTAssertTrue(runtime?.scene.navigationPath.isEmpty == true)
            facade?.snapshot = IOSAppSceneSnapshot(
                document: ShellFixtures.storedDocument(), documentState: nil,
                workspace: nil, unavailableReason: nil
            )
        }
        facade = harness.facade
        runtime = harness.runtime
        harness.runtime.requestPicker(scope: .singleFile)
        let request = try XCTUnwrap(harness.runtime.pickerRequest)
        let task = try XCTUnwrap(harness.runtime.completePicker(request, urls: [URL(fileURLWithPath: "/tmp/post.md")]))
        XCTAssertTrue(harness.runtime.isOpening)
        XCTAssertTrue(harness.runtime.scene.navigationPath.isEmpty)
        await task.value
        XCTAssertEqual(harness.runtime.scene.navigationPath, [.document])
        XCTAssertFalse(harness.runtime.isOpening)
        XCTAssertTrue(
            harness.facade.openedURLs.isEmpty,
            "Picker selection uses explicit admission, not the derived-row route"
        )
    }

    /// SwiftUI clears the sheet's item before UIKit's delegate reports the
    /// pick. Seen in the iOS 27 simulator: the pick was dropped without a message.
    func testPickDeliveredAfterTheSheetDismissesStillOpens() async throws {
        var opened: [URL] = []
        let harness = try makeHarness { url, _ in opened.append(url) }
        harness.runtime.requestPicker(scope: .directory)
        let request = try XCTUnwrap(harness.runtime.pickerRequest)
        harness.runtime.pickerPresentationEnded(request.id)
        XCTAssertNil(harness.runtime.pickerRequest)
        let picked = URL(fileURLWithPath: "/tmp/picked-folder")
        let task = try XCTUnwrap(harness.runtime.completePicker(request, urls: [picked]))
        await task.value
        XCTAssertEqual(opened, [picked])
        XCTAssertNil(harness.runtime.completePicker(request, urls: [picked]), "one terminal result per issuance")
    }

    func testDismissedPickerIsSupersededByTheNextIssuance() throws {
        var opened = false
        let harness = try makeHarness { _, _ in opened = true }
        harness.runtime.requestPicker(scope: .singleFile)
        let old = try XCTUnwrap(harness.runtime.pickerRequest)
        harness.runtime.pickerPresentationEnded(old.id)
        harness.runtime.requestPicker(scope: .directory)
        let current = try XCTUnwrap(harness.runtime.pickerRequest)
        XCTAssertNil(harness.runtime.completePicker(old, urls: [URL(fileURLWithPath: "/tmp/old.md")]))
        XCTAssertEqual(harness.runtime.pickerRequest?.id, current.id)
        XCTAssertFalse(opened)
    }

    func testFailedOpenDoesNotNavigateAndReportsUsefulError() async throws {
        let harness = try makeHarness { _, _ in throw IOSWorkspaceFailure.permissionDenied }
        harness.runtime.requestPicker(scope: .singleFile)
        let request = try XCTUnwrap(harness.runtime.pickerRequest)
        let task = try XCTUnwrap(harness.runtime.completePicker(request, urls: [URL(fileURLWithPath: "/tmp/post.md")]))
        await task.value
        XCTAssertTrue(harness.runtime.scene.navigationPath.isEmpty)
        XCTAssertEqual(harness.runtime.scene.presentedError?.title, "Couldn't Open")
        XCTAssertEqual(
            harness.runtime.scene.presentedError?.message,
            "Access is no longer available. Choose the file or folder again."
        )
        XCTAssertFalse(harness.runtime.isOpening)
    }

    func testDirectorySelectionDoesNotPushADocumentScreen() async throws {
        var scope: IOSWorkspaceScope?
        let harness = try makeHarness { _, selectedScope in scope = selectedScope }
        harness.runtime.requestPicker(scope: .directory)
        let request = try XCTUnwrap(harness.runtime.pickerRequest)
        let task = try XCTUnwrap(harness.runtime.completePicker(request, urls: [URL(fileURLWithPath: "/tmp/folder")]))
        await task.value
        XCTAssertEqual(scope, .directory)
        XCTAssertTrue(harness.runtime.scene.navigationPath.isEmpty)
    }

    func testPerformanceProbeRequiresAVisibleMountedPreviewPane() throws {
        let (runtime, container, preview) = try makeMountedPreviewPane()
        let target = try XCTUnwrap(runtime.performanceProbe.target())
        let window = try XCTUnwrap(preview.window)
        XCTAssertEqual(target.fileKind, "markdown", "The preview budget looks for this name")

        XCTAssertFalse(target.previewIsVisible(), "The source-only layout leaves the preview mounted")
        runtime.scene.updateLayout(prefersRegularWidth: true, contentWidth: 1024)
        XCTAssertFalse(target.previewIsVisible(), "UIKit has not shown the pane yet")
        container.apply(mode: runtime.scene.layout.containerMode)
        XCTAssertFalse(preview.isHidden)
        XCTAssertFalse(target.previewIsVisible(), "The pane has no frame before the next layout pass")
        XCTAssertTrue(preview.bounds.isEmpty, "Asking must not lay the pane out")
        container.layoutIfNeeded()
        XCTAssertTrue(target.previewIsVisible())
        container.isHidden = true
        XCTAssertFalse(target.previewIsVisible())
        container.isHidden = false
        window.isHidden = true
        XCTAssertFalse(target.previewIsVisible())
        window.isHidden = false
        XCTAssertTrue(target.previewIsVisible())
        runtime.scene.updateLayout(prefersRegularWidth: false, contentWidth: 390)
        XCTAssertFalse(target.previewIsVisible(), "The layout has already switched back to source")
        container.apply(mode: runtime.scene.layout.containerMode)
        XCTAssertTrue(preview.window === window)
        XCTAssertFalse(target.previewIsVisible())
    }

    func testPerformanceProbeRequiresAnAreaInsideTheWindowAndClippingAncestors() throws {
        let (runtime, container, preview) = try makeMountedPreviewPane()
        let target = try XCTUnwrap(runtime.performanceProbe.target())
        let window = try XCTUnwrap(preview.window)
        runtime.scene.updateLayout(prefersRegularWidth: true, contentWidth: 1024)
        container.apply(mode: runtime.scene.layout.containerMode)
        container.layoutIfNeeded()

        preview.frame.origin.x = window.bounds.maxX - 1
        XCTAssertTrue(target.previewIsVisible(), "A partly visible pane counts")
        preview.frame.origin.x = window.bounds.maxX
        XCTAssertFalse(target.previewIsVisible(), "The pane only touches the window's edge")

        container.frame.size.width = 100
        preview.frame.origin.x = 100
        XCTAssertTrue(target.previewIsVisible(), "The container does not clip")
        container.clipsToBounds = true
        XCTAssertFalse(target.previewIsVisible(), "The container clips the whole pane")
        preview.frame.origin.x = 99
        XCTAssertTrue(target.previewIsVisible())

        // Clipping has to follow the content offset, which is the scroll view's bounds origin.
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        container.superview?.addSubview(scrollView)
        scrollView.addSubview(container)
        container.frame.origin.y = 400
        XCTAssertFalse(target.previewIsVisible(), "The pane is below the scrolled area")
        scrollView.contentOffset.y = 400
        XCTAssertTrue(target.previewIsVisible())

        container.transform = CGAffineTransform(scaleX: CGFloat.nan, y: 1)
        XCTAssertFalse(target.previewIsVisible(), "A broken transform cannot show an area")
        container.transform = .identity
        XCTAssertTrue(target.previewIsVisible())
        preview.frame.size.height = 0
        XCTAssertFalse(target.previewIsVisible(), "A pane without an area shows nothing")
    }

    func testHostedViewsRetainTheInjectedNativeProviders() throws {
        let harness = try makeHarness { _, _ in }
        XCTAssertTrue(harness.runtime.scene.editorHostView === harness.runtime.editor.textView)
        XCTAssertTrue(harness.runtime.scene.previewHostView === harness.runtime.preview.webView)
        harness.runtime.scene.showPane(.preview)
        harness.runtime.scene.showPane(.source)
        XCTAssertTrue(harness.runtime.scene.editorHostView === harness.runtime.editor.textView)
        XCTAssertTrue(harness.runtime.scene.previewHostView === harness.runtime.preview.webView)
    }

    /// The claim `noteNewBinding` queues runs after a `Task.yield()`, so the test
    /// lets the main actor run before asserting that none was queued.
    func testReturningActiveCannotTransferFocusToAReplacementBinding() async throws {
        let harness = try makeHarness { _, _ in }
        let identity = IOSDocumentIdentity(rawValue: UUID())
        let session = DocumentSession(text: "# Original", fileKind: .markdown)
        let firstBinding = UUID()
        harness.runtime.editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: firstBinding, identity: identity, session: session,
            accessGeneration: 1, canWrite: true
        ))
        harness.runtime.editor.updateCommandFocus(for: identity, bindingID: firstBinding, isFocused: true)
        harness.runtime.scene.startObserving()
        harness.runtime.startObserving()
        harness.runtime.setSceneActive(false)
        let callsBeforeReplacement = harness.facade.setCommandFocusCalls.count
        harness.runtime.editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: UUID(), identity: identity, session: session,
            accessGeneration: 1, canWrite: true
        ))
        harness.runtime.setSceneActive(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(harness.facade.setCommandFocusCalls.count, callsBeforeReplacement)
        XCTAssertFalse(harness.runtime.editor.captureSnapshot()?.isFocused ?? true)
        harness.runtime.scene.stopObserving()
    }

    func testRepeatedSheetFactoryDoesNotRestartFindOrLoseDrafts() throws {
        let harness = try makeHarness { _, _ in }
        let context = IOSShellSheetContext(
            facade: harness.facade, editor: harness.runtime.editor, presentation: .findReplace
        )
        let first = harness.runtime.scene.surfaces.makeAuthoringPanel?(.findReplace, context)
        harness.runtime.authoring.find.replacement = "Retain this draft"
        let generation = harness.runtime.authoring.find.queryGeneration
        let second = harness.runtime.scene.surfaces.makeAuthoringPanel?(.findReplace, context)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertEqual(harness.runtime.authoring.find.queryGeneration, generation)
        XCTAssertEqual(harness.runtime.authoring.find.replacement, "Retain this draft")
        context.notifyDismissed()
        XCTAssertEqual(harness.runtime.authoring.find.replacement, "")
    }

    func testOSOpenRetiresPresentedPickerBeforeStartingTheNewOpen() async throws {
        var runtime: IOSProductionRuntime?
        var opened: [URL] = []
        let harness = try makeHarness { url, _ in
            XCTAssertNil(runtime?.pickerRequest)
            XCTAssertFalse(runtime?.showOpenChoices ?? true)
            XCTAssertEqual(runtime?.authoring.find.replacement, "")
            opened.append(url)
        }
        runtime = harness.runtime
        harness.runtime.requestPicker(scope: .singleFile)
        let old = try XCTUnwrap(harness.runtime.pickerRequest)
        harness.runtime.showOpenChoices = true
        harness.runtime.authoring.find.replacement = "Old draft"
        let delivered = URL(fileURLWithPath: "/tmp/os-delivery.md")
        await harness.runtime.openURL(delivered)
        XCTAssertNil(harness.runtime.completePicker(old, urls: [URL(fileURLWithPath: "/tmp/old-picker.md")]))
        XCTAssertEqual(opened, [delivered])
    }

    func testActiveMountedDetailClaimsTheNewBinding() async throws {
        let harness = try makeHarness { _, _ in }
        harness.runtime.startObserving()
        let identity = IOSDocumentIdentity(rawValue: UUID())
        let bindingID = UUID()
        harness.runtime.editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: bindingID, identity: identity, session: DocumentSession(text: "New", fileKind: .markdown),
            accessGeneration: 1, canWrite: true
        ))
        try await waitUntil {
            harness.facade.setCommandFocusCalls.contains {
                $0.focused && $0.identity == identity && $0.bindingID == bindingID
            }
        }
    }

    func testFocusRejectedDuringAttachRetriesAtTheSettledAccessSnapshot() async throws {
        let harness = try makeHarness { _, _ in }
        harness.facade.commandFocusResult = false
        harness.runtime.startObserving()
        let identity = IOSDocumentIdentity(rawValue: UUID())
        let bindingID = UUID()
        harness.runtime.editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: bindingID, identity: identity, session: DocumentSession(text: "New", fileKind: .markdown),
            accessGeneration: 1, canWrite: false
        ))
        try await waitUntil { !harness.facade.setCommandFocusCalls.isEmpty }
        let rejectedCalls = harness.facade.setCommandFocusCalls.count
        harness.facade.commandFocusResult = true
        harness.runtime.editor.updateAccess(for: identity, bindingID: bindingID, generation: 1, canWrite: true)
        try await waitUntil { harness.facade.setCommandFocusCalls.count > rejectedCalls }
        XCTAssertEqual(harness.facade.setCommandFocusCalls.last?.bindingID, bindingID)
        XCTAssertEqual(harness.facade.setCommandFocusCalls.last?.identity, identity)
    }

    func testSceneDisconnectRetriesFailedCloseAndReleasesRuntime() async throws {
        let closed = expectation(description: "Disconnected writer closed on retry")
        var attempts = 0
        let harness = try makeHarness(shutdown: {
            attempts += 1
            if attempts == 2 { closed.fulfill() }
            return attempts >= 2
        }) { _, _ in }
        let shutdown = Task { await harness.runtime.shutdownDisconnectedScene() }
        await fulfillment(of: [closed], timeout: 5)
        await shutdown.value
        let finished = await harness.runtime.shutdown()
        XCTAssertTrue(finished)
        XCTAssertEqual(attempts, 2)
        XCTAssertNil(harness.runtime.preview.webView.navigationDelegate)
    }

    func testShutdownPreservesARetainedWriterThenInvalidatesOnlyAfterClose() async throws {
        @MainActor final class CloseState {
            var canClose = false
            var attempts = 0
        }

        let state = CloseState()
        let harness = try makeHarness(shutdown: {
            state.attempts += 1
            return state.canClose
        }) { _, _ in }
        harness.runtime.stopObserving()
        XCTAssertEqual(state.attempts, 0, "Ordinary view disappearance is not scene disposal")
        let retained = await harness.runtime.shutdown()
        XCTAssertFalse(retained)
        XCTAssertNotNil(harness.runtime.preview.webView.navigationDelegate)
        state.canClose = true
        let closed = await harness.runtime.shutdown()
        XCTAssertTrue(closed)
        XCTAssertNil(harness.runtime.preview.webView.navigationDelegate)
        let closedAgain = await harness.runtime.shutdown()
        XCTAssertTrue(closedAgain)
        XCTAssertEqual(state.attempts, 2)
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for binding-specific command focus")
        throw IOSDocumentFailure.unavailable
    }

    /// The production preview pane mounted in a shown window, still in the source-only layout.
    private func makeMountedPreviewPane() throws
        -> (runtime: IOSProductionRuntime, container: IOSDualPaneContainerView, preview: UIView)
    {
        let runtime = try makeHarness { _, _ in }.runtime
        runtime.editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: UUID(), identity: IOSDocumentIdentity(rawValue: UUID()),
            session: DocumentSession(text: "Preview", fileKind: .markdown), accessGeneration: 1, canWrite: true
        ))
        let window = try makeHostedTestWindow()
        let controller = UIViewController()
        let container = IOSDualPaneContainerView(frame: window.bounds)
        let preview = try XCTUnwrap(runtime.scene.previewHostView)
        container.setPanes(editor: runtime.scene.editorHostView, preview: preview)
        controller.view.addSubview(container)
        window.rootViewController = controller
        window.isHidden = false
        addTeardownBlock { @MainActor in window.isHidden = true }
        return (runtime, container, preview)
    }

    private func makeHarness(
        shutdown: @escaping @MainActor () async -> Bool = { true },
        open: @escaping @MainActor (URL, IOSWorkspaceScope) async throws -> Void
    ) throws -> (runtime: IOSProductionRuntime, facade: FakeSceneFacade) {
        let editor = IOSSourceEditorController()
        let preview = PreviewController()
        let assets = IOSWorkspaceAccessFactory.makeProduction(recentKey: "SurfaceTests.\(UUID().uuidString)")
        let facade = FakeSceneFacade(capabilities: IOSSceneCapabilities(
            editor: editor, documents: nil, workspace: assets, preview: preview, assets: assets
        ))
        let runtime = try IOSProductionRuntime(
            controller: facade, editor: editor, preview: preview,
            currentGrant: { nil }, refreshWorkspace: {}, openPickedURL: open, shutdown: shutdown
        )
        addTeardownBlock { @MainActor in
            runtime.stopObserving()
            runtime.preview.invalidate()
        }
        return (runtime, facade)
    }
}
