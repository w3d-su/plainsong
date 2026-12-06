@testable import EditorKit
@testable import Plainsong
import XCTest

@MainActor
final class EditorPreviewScrollCoordinatorTests: XCTestCase {
    @MainActor
    private final class TestClock {
        var now: UInt64

        init(now: UInt64) {
            self.now = now
        }
    }

    func testNavigationBypassesPreviewOwnerWithoutAllowingEditorEchoToUndoIt() {
        let coordinator = EditorPreviewScrollCoordinator()
        let document = EditorDocumentIdentity(rawValue: "file:///post.md")
        var deliveredLines: [Int] = []
        var deliveredDocumentIdentifiers: [String?] = []
        let clock = TestClock(now: 1_000_000_000)
        coordinator.installClockForTesting { clock.now }
        coordinator.installPreviewScrollDeliveryOverrideForTesting { line, _, documentIdentifier, completion in
            deliveredLines.append(line)
            deliveredDocumentIdentifiers.append(documentIdentifier)
            completion(true)
        }

        coordinator.previewScrolled(to: 1)
        XCTAssertEqual(coordinator.scrollOwner, .preview)
        clock.now += 90_000_000
        coordinator.editorProxy.onScrollIntent?(
            .navigation(line: 42, documentIdentity: document)
        )

        // Past the first claim's 100 ms window: only the navigation's re-arm keeps it.
        clock.now += 20_000_000
        XCTAssertEqual(coordinator.scrollOwner, .preview, "Navigation must re-arm preview ownership")
        XCTAssertEqual(deliveredLines, [42])
        XCTAssertEqual(deliveredDocumentIdentifiers, [document.rawValue])
        XCTAssertEqual(
            coordinator.previewScrollDeliveryReceipt,
            PreviewScrollDeliveryReceipt(
                requestID: 1,
                line: 42,
                documentIdentifier: document.rawValue,
                ownerAtDispatch: .preview,
                succeeded: true
            )
        )

        coordinator.editorProxy.onScrollIntent?(.viewportChanged(line: 1))
        XCTAssertEqual(deliveredLines, [42], "Preview-driven editor echo must stay suppressed")
        clock.now += 80_000_000
        XCTAssertEqual(coordinator.scrollOwner, .none)
    }

    func testViewportTrafficClaimsEditorOwnershipWithoutReceiptsAndDecays() {
        let coordinator = EditorPreviewScrollCoordinator()
        let clock = TestClock(now: 5_000_000_000)
        var deliveries: [(line: Int, documentIdentifier: String?)] = []
        coordinator.installClockForTesting { clock.now }
        coordinator.installPreviewScrollDeliveryOverrideForTesting { line, _, documentIdentifier, _ in
            deliveries.append((line, documentIdentifier))
        }
        coordinator.setEditorScrollForwardingEnabled(true)

        coordinator.editorProxy.onScrollIntent?(.viewportChanged(line: 10))
        coordinator.editorProxy.onScrollIntent?(.viewportChanged(line: 11))
        XCTAssertEqual(deliveries.map(\.line), [10, 11])
        XCTAssertEqual(deliveries.map(\.documentIdentifier), [nil, nil])
        XCTAssertNil(coordinator.previewScrollDeliveryReceipt, "Viewport traffic leaves no receipt")
        XCTAssertEqual(coordinator.scrollOwner, .editor)

        coordinator.previewScrolled(to: 3)
        XCTAssertEqual(coordinator.scrollOwner, .editor, "The editor owns scrolling for 100 ms")

        clock.now += EditorPreviewScrollCoordinator.ownerDecayNanoseconds - 1
        XCTAssertEqual(coordinator.scrollOwner, .editor)
        clock.now += 1
        XCTAssertEqual(coordinator.scrollOwner, .none)
        coordinator.previewScrolled(to: 3)
        XCTAssertEqual(coordinator.scrollOwner, .preview)
    }

    /// Gate PT7 (`docs/preview-text-editing-design.md`): an edit typed in the preview takes
    /// the scroll owner, even from an editor scrolling at that moment, so the viewport
    /// change its write causes in the editor is not sent back to the preview.
    func testATextEditFromThePreviewKeepsTheEditorsViewportChangeFromThePreview() {
        let coordinator = EditorPreviewScrollCoordinator()
        let clock = TestClock(now: 7_000_000_000)
        var deliveredLines: [Int] = []
        coordinator.installClockForTesting { clock.now }
        coordinator.installPreviewScrollDeliveryOverrideForTesting { line, _, _, _ in
            deliveredLines.append(line)
        }
        coordinator.setEditorScrollForwardingEnabled(true)
        coordinator.editorProxy.onScrollIntent?(.viewportChanged(line: 10))
        XCTAssertEqual(coordinator.scrollOwner, .editor)

        coordinator.previewWillEditText()
        XCTAssertEqual(coordinator.scrollOwner, .preview)
        coordinator.editorProxy.onScrollIntent?(.viewportChanged(line: 20))
        XCTAssertEqual(deliveredLines, [10], "The write's viewport change stays in the editor")

        clock.now += EditorPreviewScrollCoordinator.ownerDecayNanoseconds
        XCTAssertEqual(coordinator.scrollOwner, .none)
        coordinator.editorProxy.onScrollIntent?(.viewportChanged(line: 30))
        XCTAssertEqual(deliveredLines, [10, 30], "Scroll sync behaves as before once the claim decays (D4)")
    }

    func testFailedPreviewDeliveryProducesObservableReceipt() {
        let coordinator = EditorPreviewScrollCoordinator()
        let document = EditorDocumentIdentity(rawValue: "file:///post.md")
        coordinator.installPreviewScrollDeliveryOverrideForTesting { _, _, _, completion in
            completion(false)
        }

        coordinator.editorProxy.onScrollIntent?(
            .navigation(line: 42, documentIdentity: document)
        )

        XCTAssertEqual(
            coordinator.previewScrollDeliveryReceipt,
            PreviewScrollDeliveryReceipt(
                requestID: 1,
                line: 42,
                documentIdentifier: document.rawValue,
                ownerAtDispatch: .none,
                succeeded: false
            )
        )
    }

    func testMissingPreviewControllerProducesImmediateFailureReceipt() {
        let coordinator = EditorPreviewScrollCoordinator()
        let document = EditorDocumentIdentity(rawValue: "file:///post.md")

        coordinator.editorProxy.onScrollIntent?(
            .navigation(line: 42, documentIdentity: document)
        )

        XCTAssertEqual(
            coordinator.previewScrollDeliveryReceipt,
            PreviewScrollDeliveryReceipt(
                requestID: 1,
                line: 42,
                documentIdentifier: document.rawValue,
                ownerAtDispatch: .none,
                succeeded: false
            )
        )
    }
}
