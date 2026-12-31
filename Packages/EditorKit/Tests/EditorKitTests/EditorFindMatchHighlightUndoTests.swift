import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditorFindMatchHighlightUndoTests: XCTestCase {
    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    /// Undo inserts the deleted text with the attributes it had, so a match that was deleted
    /// while Find was open comes back with its marker after Find has closed.
    func testUndoAfterClosingFindDoesNotKeepTheOldHighlight() throws {
        let source = "alpha needle beta"
        let match = (source as NSString).range(of: "needle")
        let find = EditorFindMatchHighlightRequest(generation: 1, matches: [match], currentIndex: 0)
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(
            source: source, selection: match, findMatchHighlight: find, selectionBinding: .constant(nil)
        )
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: fixture.textView))
        XCTAssertNotNil(attribute(EditorFindMatchHighlightMarker.attribute, in: storage, at: match.location))

        fixture.textView.delete(nil)
        let model = fixture.model
        XCTAssertEqual(model.source, "alpha  beta")
        let closed = MarkdownTextView(
            text: Binding(get: { model.source }, set: { model.source = $0 }),
            styledText: nil,
            selection: .constant(nil),
            showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "replace-r0"),
            documentBindingID: model.bindingID,
            documentSourceContract: model.makeContract(),
            findMatchHighlight: nil
        )
        closed.updateRepresentedTextView(fixture.scrollView, coordinator: fixture.coordinator)
        XCTAssertNil(fixture.coordinator.appliedFindMatchHighlight)

        fixture.textView.undoManager?.undo()
        XCTAssertEqual(model.source, source)
        let restoredMarker = try XCTUnwrap(
            attribute(EditorFindMatchHighlightMarker.attribute, in: storage, at: match.location)
                as? EditorFindMatchHighlightMarker,
            "Control: Undo must bring the marker back, otherwise this test cannot fail"
        )
        XCTAssertEqual(restoredMarker.generation, 1)
        XCTAssertNotNil(
            attribute(.backgroundColor, in: storage, at: match.location),
            "Undo must restore the old Find colour together with the old marker"
        )
        EditorReplaceBatchSpikeSupport.applyPresentation(
            source, selection: NSRange(location: 0, length: 0), revision: 2, to: fixture.textView
        )

        XCTAssertNil(
            attribute(EditorFindMatchHighlightMarker.attribute, in: storage, at: match.location),
            "a marker must not outlive the search it belongs to"
        )
        XCTAssertNil(
            attribute(.backgroundColor, in: storage, at: match.location),
            "the match color must go away with its marker"
        )
    }

    private func attribute(_ key: NSAttributedString.Key, in storage: NSTextStorage, at location: Int) -> Any? {
        storage.attribute(key, at: location, effectiveRange: nil)
    }
}
