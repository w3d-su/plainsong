import AppKit
@testable import EditorKit
import STTextView
import XCTest

@MainActor
final class EditorDirectInputTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testSingleCaretServicesAndExternalDropReportRefusalAfterPreflight() throws {
        let fixture = try makeFixture()
        let view = fixture.textView
        let drag = ExternalDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        XCTAssertTrue(drag.draggingPasteboard.setString("X", forType: .string))
        let before = fixture.model.writerActivations
        fixture.model.rejectsPublications = true
        XCTAssertFalse(view.readSelection(from: drag.draggingPasteboard, type: .string))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertFalse(view.performDragOperation(drag))
        XCTAssertEqual(view.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertEqual(fixture.model.writerActivations, before + 2)
        XCTAssertEqual(fixture.model.publications.count, 2)
        XCTAssertEqual(view.text, "abcd")
        XCTAssertNil(fixture.model.activeWriterInstallation)
        XCTAssertFalse(view.undoManager?.canUndo == true)
        fixture.model.rejectsPublications = false
        XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertEqual(view.text, "aXbcd")
    }

    func testReadOnlyOrComposingEditorDeclinesTextAndImageDragBeforeMovingSelection() throws {
        for composing in [true, false] {
            let fixture = try makeFixture()
            let view = fixture.textView
            let drag = ExternalDrag()
            defer { drag.draggingPasteboard.releaseGlobally() }
            view.imageFileDropHandler = { _, _ in
                XCTFail("An ineligible editor must not start image placement")
                return true
            }
            if composing {
                view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
            } else {
                view.isEditable = false
                view.insertText("X", replacementRange: .notFound)
                view.insertNewline(nil)
                view.insertTab(nil)
                view.insertParagraphSeparator(nil)
                view.insertLineBreak(nil)
                XCTAssertEqual(view.text, "abcd")
            }
            let selection = view.selectedRange()
            let mark = view.markedRange()
            for image in [false, true] {
                drag.draggingPasteboard.clearContents()
                if image {
                    let url = URL(fileURLWithPath: "/tmp/blocked.png")
                    XCTAssertTrue(drag.draggingPasteboard.writeObjects([url as NSURL]))
                    XCTAssertEqual(MarkdownSTTextView.imageFileURLs(from: drag.draggingPasteboard), [url])
                } else {
                    XCTAssertTrue(drag.draggingPasteboard.setString("X", forType: .string))
                }
                XCTAssertEqual(view.draggingEntered(drag), [])
                XCTAssertEqual(view.draggingUpdated(drag), [])
                XCTAssertFalse(view.performDragOperation(drag))
                XCTAssertEqual(view.markedRange(), mark)
                XCTAssertEqual(view.selectedRange(), selection)
            }
            XCTAssertTrue(fixture.model.publications.isEmpty)
            XCTAssertNil(fixture.model.activeWriterInstallation)
        }
    }

    func testDisablingInputCancelsCompositionAndRefusesLateIMEUpdate() throws {
        for replacement in [NSRange.notFound, NSRange(location: 1, length: 2)] {
            let fixture = try makeFixture()
            let view = fixture.textView
            let history = try XCTUnwrap(view.undoManager)
            view.insertText("A", replacementRange: NSRange(location: 0, length: 1))
            let base = fixture.model.snapshot
            let publications = fixture.model.publications
            let activations = fixture.model.writerActivations
            view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: replacement)
            XCTAssertTrue(view.hasMarkedText())
            view.isEditable = false
            XCTAssertNil(view.inputContext)
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(view.text, base.source)
            XCTAssertFalse(fixture.coordinator.hasPendingWriterLease)
            view.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0), replacementRange: replacement)
            view.insertText("注", replacementRange: .notFound)
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertFalse(fixture.coordinator.hasPendingWriterLease)
            XCTAssertEqual(view.text, base.source)
            XCTAssertEqual(fixture.model.snapshot, base)
            XCTAssertEqual(fixture.model.publications, publications)
            XCTAssertEqual(fixture.model.writerActivations, activations)
            XCTAssertTrue(history.isUndoRegistrationEnabled)
            view.isEditable = true
            history.undo()
            XCTAssertEqual(fixture.model.source, "abcd")
        }
    }
}

extension EditorDirectInputTests {
    func testMultiRangeCommandsUseNativeInputInsteadOfASingleCaretBehavior() throws {
        for character in ["(", "\"", "*", ")", "#"] {
            let fixture = try makeFixture("() ()", offsets: [1, 4])
            fixture.textView.insertText(character, replacementRange: .notFound)
            let expected = "(\(character)) (\(character))"
            try checkHistory(fixture, original: "() ()", expected: expected)
        }
        let fixture = try makeFixture("() ()", offsets: [1, 4])
        fixture.textView.deleteBackward(nil)
        try checkHistory(fixture, original: "() ()", expected: ") )")
    }

    func testMultiRangeWhitespaceAndNewlinesDoNotExpandASingleListItem() throws {
        let commands: [(String, (MarkdownSTTextView) -> Void)] = [
            ("\n", { $0.insertNewline(nil) }), ("\t", { $0.insertTab(nil) }),
            ("\u{2028}", { $0.insertLineBreak(nil) }), ("\u{2029}", { $0.insertParagraphSeparator(nil) }),
        ]
        for (character, command) in commands {
            let fixture = try makeFixture("- a\n- b", offsets: [3, 7])
            command(fixture.textView)
            try checkHistory(fixture, original: "- a\n- b", expected: "- a\(character)\n- b\(character)")
        }
    }

    func testEveryKeyboardDeletionChecksTheWriterAndReplaysAtomically() throws {
        let commands: [(String, (MarkdownSTTextView) -> Void)] = [
            ("backward", { $0.deleteBackward(nil) }), ("forward", { $0.deleteForward(nil) }),
            ("decomposing", { $0.deleteBackwardByDecomposingPreviousCharacter(nil) }),
            ("word backward", { $0.deleteWordBackward(nil) }), ("word forward", { $0.deleteWordForward(nil) }),
            ("line start", { $0.deleteToBeginningOfLine(nil) }), ("line end", { $0.deleteToEndOfLine(nil) }),
            ("paragraph start", { $0.deleteToBeginningOfParagraph(nil) }),
            ("paragraph end", { $0.deleteToEndOfParagraph(nil) }),
        ]
        let source = "abcd\nabcd"
        for (name, command) in commands {
            for offsets in [[2], [2, 7]] {
                let fixture = try makeFixture(source, offsets: offsets)
                let view = fixture.textView
                view.isEditable = false
                command(view)
                XCTAssertTrue(fixture.model.publications.isEmpty, name)
                XCTAssertNil(fixture.model.activeWriterInstallation, name)
                view.isEditable = true
                fixture.model.rejectsPublications = true
                view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
                command(view)
                XCTAssertEqual(fixture.model.publications.count, 1, name)
                XCTAssertEqual(view.text, source, name)
                XCTAssertFalse(view.undoManager?.canUndo == true, name)
                fixture.model.rejectsPublications = false
                try setCarets(offsets, in: view)
                view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
                command(view)
                let edited = fixture.model.source
                let lines = edited.components(separatedBy: "\n")
                XCTAssertEqual(lines.count, 2, name)
                XCTAssertNotEqual(lines.first, "abcd", name)
                XCTAssertEqual(lines.last, offsets.count == 2 ? lines.first : "abcd", name)
                try checkHistory(fixture, original: source, expected: edited, previousPublications: 1)
            }
        }
    }

    func testYankAndWordCaseSurviveWriterReleaseAndRevisionAdvance() throws {
        let fixture = try makeFixture("abcdX", offsets: [4])
        fixture.textView.deleteToEndOfLine(nil)
        try setCarets([1, 3], in: fixture.textView)
        fixture.textView.yank(nil)
        try checkHistory(fixture, original: "abcd", expected: "aXbcXd", previousPublications: 1)
        let words = try makeFixture("abc def", offsets: [1, 5])
        words.textView.uppercaseWord(nil)
        // STTextView's selectWord uses the last selection.
        try checkHistory(words, original: "abc def", expected: "abc DEF")
    }

    func testDecomposingDeletionMatchesTextViewAndPreservesExactSourceOnUndo() throws {
        let native = NSTextView(usingTextLayoutManager: true)
        let clusters = ["é", "e\u{301}", "Ǻ", "가", "🇫🇷", "🐬", "👨‍👨‍👧", "\r\n"]
        var source = ""
        var expected = ""
        var offsets: [Int] = []
        var expectedCarets: [Int] = []
        for cluster in clusters {
            native.string = "a" + cluster
            source.append(native.string)
            offsets.append(source.utf16.count)
            native.setSelectedRange(NSRange(location: native.string.utf16.count, length: 0))
            native.deleteBackwardByDecomposingPreviousCharacter(nil)
            expected.append(native.string)
            expectedCarets.append(expected.utf16.count)
        }
        let fixture = try makeFixture(source, offsets: offsets)
        fixture.textView.deleteBackwardByDecomposingPreviousCharacter(nil)
        XCTAssertEqual(Array(fixture.model.source.utf16), Array(expected.utf16))
        XCTAssertEqual(fixture.textView.textLayoutManager.textSelections.flatMap(\.textRanges).map {
            NSRange($0, in: fixture.textView.textContentManager)
        }, expectedCarets.map { NSRange(location: $0, length: 0) })
        try checkHistory(fixture, original: source, expected: expected)
        XCTAssertEqual(Array(fixture.model.source.utf16), Array(source.utf16))
    }

    func testOverlappingDeletionsAreRefusedBeforeAnyRangeChanges() throws {
        let fixture = try makeFixture("abcd", offsets: [1, 2])
        let view = fixture.textView
        view.deleteWordForward(nil)
        view.deleteToEndOfLine(nil)
        view.deleteToBeginningOfParagraph(nil)
        XCTAssertEqual(view.text, "abcd")
        XCTAssertTrue(fixture.model.publications.isEmpty)
        XCTAssertFalse(view.undoManager?.canUndo == true)

        view.deleteBackward(nil)
        try checkHistory(fixture, original: "abcd", expected: "cd")
    }

    func testReconciledSourceDropsBothEarlierAndStagedActions() throws {
        let fixture = try makeFixture()
        fixture.textView.insertText("!", replacementRange: .notFound)
        try setCarets([0, 4], in: fixture.textView)
        fixture.model.reconcilesPublication = { _ in "peer" }
        fixture.textView.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(fixture.textView.text, "peer")
        XCTAssertEqual(fixture.model.source, "peer")
        let history = try XCTUnwrap(fixture.textView.undoManager)
        XCTAssertFalse(history.canUndo || history.canRedo)
        XCTAssertNil(fixture.coordinator.multiRangeUndo)
    }

    func testNavigationAndViewportWaitForTheFinalMultiRangeSource() throws {
        let fixture = try makeFixture("abcd", offsets: [1, 3])
        let coordinator = fixture.coordinator
        let view = fixture.textView
        view.layoutSubtreeIfNeeded()
        let request = try EditorNavigationRequest(
            id: 1, documentIdentity: XCTUnwrap(coordinator.currentDocumentIdentity),
            selection: NSRange(location: 0, length: 0)
        )
        coordinator.observeNavigationCommand(.navigate(request))
        defer { coordinator.cancelPendingNavigationTasks() }
        coordinator.lastVisibleTextRange = nil
        var reports = 0
        coordinator.visibleRangeChangeHandler = { [weak coordinator] _ in
            XCTAssertNil(coordinator?.multiRangeUndo)
            reports += 1
        }
        fixture.model.onAcceptedPublication = { [weak coordinator] _ in
            XCTAssertNil(coordinator?.navigationInputDeferralTask)
        }
        view.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(fixture.model.publications, ["aXbcXd"])
        XCTAssertNotNil(coordinator.navigationInputDeferralTask)
        XCTAssertEqual(reports, 1)
    }

    func testNoOpRejectionRestoresCaretsAndRequestsLayout() throws {
        let fixture = try makeFixture("ABC DEF", offsets: [1, 5])
        let view = fixture.textView
        view.layoutSubtreeIfNeeded()
        fixture.model.rejectsPublications = true
        view.uppercaseWord(nil)
        XCTAssertEqual(fixture.model.publications, ["ABC DEF"])
        XCTAssertEqual(view.textLayoutManager.textSelections.flatMap(\.textRanges).map {
            NSRange($0, in: view.textContentManager).location
        }, [1, 5])
        XCTAssertTrue(view.needsLayout)
        XCTAssertTrue(view.needsDisplay)
    }

    func testReplayInsideARegistrationSuspensionRestoresRegistrationBeforeOpeningTheInverseGroup() throws {
        for refused in [false, true] {
            let fixture = try makeFixture("abcd", offsets: [1, 3])
            let view = fixture.textView
            let history = try XCTUnwrap(view.undoManager)
            if refused {
                history.beginUndoGrouping()
                history.registerUndo(withTarget: fixture.model) { _ in XCTFail("Stale history was replayed") }
                history.endUndoGrouping()
            }
            view.insertText("X", replacementRange: .notFound)
            fixture.model.rejectsWriterActivations = refused
            view.inputUndo.perform {
                XCTAssertTrue(view.inputUndo.suppressRejectedInput(in: view))
                XCTAssertFalse(history.isUndoRegistrationEnabled)
                history.undo()
                XCTAssertTrue(history.isUndoRegistrationEnabled)
            }
            XCTAssertTrue(history.isUndoRegistrationEnabled)
            XCTAssertEqual(history.groupingLevel, 0)
            XCTAssertEqual(fixture.model.source, refused ? "aXbcXd" : "abcd")
            XCTAssertNil(fixture.coordinator.sourceHistoryObserver)
            XCTAssertFalse(history.canUndo)
            XCTAssertEqual(history.canRedo, !refused)
            if !refused {
                view.inputUndo.perform {
                    XCTAssertTrue(view.inputUndo.suppressRejectedInput(in: view))
                    history.redo()
                    XCTAssertTrue(history.isUndoRegistrationEnabled)
                }
                XCTAssertEqual(fixture.model.source, "aXbcXd")
                XCTAssertTrue(history.canUndo)
                XCTAssertEqual(history.groupingLevel, 0)
            }
        }
    }

    private func makeFixture(_ source: String = "abcd", offsets: [Int] = [1]) throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        fixture.model.requiresActiveWriter = true
        try setCarets(offsets, in: fixture.textView)
        return fixture
    }

    private func setCarets(_ offsets: [Int], in view: MarkdownSTTextView) throws {
        view.textLayoutManager.textSelections = try offsets.map { offset in
            let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 0), in: view.textContentManager))
            return NSTextSelection(range: range, affinity: .downstream, granularity: .character)
        }
    }

    private func checkHistory(
        _ fixture: Fixture, original: String, expected: String, previousPublications: Int = 0
    ) throws {
        let history = try XCTUnwrap(fixture.textView.undoManager)
        XCTAssertEqual(fixture.model.source, expected)
        XCTAssertEqual(fixture.model.publications.count, previousPublications + 1)
        XCTAssertTrue(fixture.coordinator.isUserEditing)
        for (index, next) in [original, expected, original].enumerated() {
            fixture.model.activeWriterInstallation = nil
            fixture.model.revision += 1
            if index == 1 { history.redo() } else { history.undo() }
            XCTAssertEqual(fixture.model.source, next)
            XCTAssertEqual(fixture.textView.text, next)
            XCTAssertEqual(fixture.model.publications.count, previousPublications + index + 2)
            XCTAssertEqual(history.groupingLevel, 0)
        }
    }
}

private final class ExternalDrag: NSObject, NSDraggingInfo {
    @MainActor let draggingPasteboard = NSPasteboard.withUniqueName()
    @MainActor override init() {
        super.init()
    }

    var draggingDestinationWindow: NSWindow? {
        nil
    }

    var draggingSourceOperationMask: NSDragOperation {
        .move
    }

    var draggingLocation: NSPoint {
        .zero
    }

    var draggedImageLocation: NSPoint {
        .zero
    }

    var draggedImage: NSImage? {
        nil
    }

    var draggingSource: Any? {
        nil
    }

    var draggingSequenceNumber: Int {
        1
    }

    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight {
        .none
    }

    func resetSpringLoading() {}
    func slideDraggedImage(to _: NSPoint) {}
    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions, for _: NSView?, classes _: [AnyClass],
        searchOptions _: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using _: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
