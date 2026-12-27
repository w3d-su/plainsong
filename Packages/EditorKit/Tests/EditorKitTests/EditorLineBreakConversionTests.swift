import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import XCTest

/// Format ▸ Line Breaks through the editor (project-reference.md §6.3): one writer-activated
/// change, one Undo step, the sheet's answer, refusals, and focus back in the editor.
@MainActor
final class EditorLineBreakConversionTests: XCTestCase {
    private typealias Support = EditorLineBreakConversionTestSupport

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testSoftToHardConvertsTheDocumentAsOneChangeAndOneUndoStep() throws {
        let original = "one\ntwo\nthree\n\nfour\nfive"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: original)
        // Typing before the conversion stays its own Undo step.
        fixture.textView.insertText("!", replacementRange: NSRange(location: original.utf16.count, length: 0))
        let source = original + "!"
        let caret = NSRange(location: 1, length: 0)
        fixture.textView.textSelection = caret
        let writers = fixture.model.writerActivations
        let publications = fixture.model.publications.count
        let changes = NativeTextChangeCounter(fixture.textView)
        defer { changes.stop() }
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        let expected = "one\\\ntwo\\\nthree\n\nfour\\\nfive!"
        XCTAssertEqual(Support.convertedCount(outcomes.last), 3)
        XCTAssertEqual(fixture.model.source, expected)
        XCTAssertEqual(Support.viewText(fixture), expected)
        XCTAssertEqual(fixture.model.writerActivations - writers, 1, "one writer activation")
        XCTAssertEqual(fixture.model.publications.count - publications, 1, "one publication")
        XCTAssertEqual(changes.count, 1, "one native change")
        XCTAssertEqual(presenter.summaries.map(\.convertedCount), [3])
        XCTAssertEqual(presenter.summaries.first?.isSelection, false, "a caret converts the whole document")
        XCTAssertTrue(
            presenter.windows.first.flatMap { $0 } === fixture.window,
            "the sheet attaches to the editor's window"
        )
        XCTAssertTrue(fixture.window.firstResponder === fixture.textView, "focus stays in the editor")
        XCTAssertEqual(fixture.textView.selectedRange(), caret)
        XCTAssertFalse(fixture.coordinator.isLineBreakConversionSheetOpen)

        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, source, "one Undo restores the whole conversion")
        XCTAssertEqual(Support.viewText(fixture), source)
        XCTAssertEqual(fixture.textView.selectedRange(), caret)
        fixture.textView.undoManager?.redo()
        XCTAssertEqual(fixture.model.source, expected)
        fixture.textView.undoManager?.undo()
        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, original, "the typing before was the next step")
        XCTAssertFalse(fixture.model.isDirty)
    }

    func testSelectionConvertsOnlyTheLineBreaksItOverlaps() throws {
        let source = "a\nb\nc\nd"
        // "b\nc": overlaps only the line break after b.
        let selection = NSRange(location: 2, length: 3)
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source, selection: selection)
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        XCTAssertEqual(Support.convertedCount(outcomes.last), 1)
        XCTAssertEqual(fixture.model.source, "a\nb\\\nc\nd")
        XCTAssertEqual(presenter.summaries.first?.isSelection, true)
        XCTAssertEqual(
            fixture.textView.selectedRange(),
            NSRange(location: 2, length: 4),
            "the selection keeps its text"
        )
        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertEqual(fixture.textView.selectedRange(), selection)
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testHardToSoftAndParagraphsKeepLineEndingsInOneStep() throws {
        let source = "a\\\r\nb  \r\nc\r\n\r\nd\r\ne"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        Support.convert(.hardToSoft, in: fixture, presenter: presenter)
        XCTAssertEqual(fixture.model.source, "a\r\nb\r\nc\r\n\r\nd\r\ne")
        Support.convert(.softToParagraphs, in: fixture, presenter: presenter)
        XCTAssertEqual(fixture.model.source, "a\r\n\r\nb\r\n\r\nc\r\n\r\nd\r\n\r\ne")

        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, "a\r\nb\r\nc\r\n\r\nd\r\ne")
        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, source)
    }

    func testCancelLeavesTheSourceUndoAndFocusAlone() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let writers = fixture.model.writerActivations
        let presenter = RecordingLineBreakConversionPresenter(.cancel)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        XCTAssertEqual(outcomes.last, .cancelled)
        XCTAssertEqual(presenter.summaries.map(\.convertedCount), [1])
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertEqual(fixture.model.writerActivations, writers)
        XCTAssertEqual(fixture.model.publications, [])
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
        XCTAssertTrue(fixture.window.firstResponder === fixture.textView)
    }

    func testNothingToConvertExplainsWithoutWriting() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.hardToSoft, in: fixture, presenter: presenter)

        guard case let .nothingToConvert(conversion) = outcomes.last else {
            return XCTFail("expected nothingToConvert, got \(String(describing: outcomes.last))")
        }
        XCTAssertTrue(conversion.isEmpty)
        XCTAssertEqual(presenter.summaries.first?.confirmsConversion, false, "the sheet only explains")
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertEqual(fixture.model.publications, [])
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testPlanningRefusesReadOnlyPendingWriterAndUninstalledDocument() throws {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one\ntwo")
        let presenter = RecordingLineBreakConversionPresenter(.convert)
        fixture.textView.isEditable = false
        XCTAssertEqual(Support.convert(.softToHard, in: fixture, presenter: presenter).last, .refused(.busy))
        fixture.textView.isEditable = true
        XCTAssertTrue(fixture.coordinator.beginAsynchronousTextMutationLease(in: fixture.textView))
        XCTAssertEqual(Support.convert(.softToHard, in: fixture, presenter: presenter).last, .refused(.busy))
        fixture.coordinator.endAsynchronousTextMutationLease()
        fixture.coordinator.revokeInstalledDocumentBinding(in: fixture.textView)
        XCTAssertEqual(Support.convert(.softToHard, in: fixture, presenter: presenter).last, .refused(.noDocument))
        XCTAssertTrue(presenter.summaries.isEmpty)
        XCTAssertTrue(fixture.model.publications.isEmpty)
    }

    func testUnrelatedAttachedSheetBlocksConversion() throws {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one\ntwo")
        let sheet = NSWindow()
        fixture.window.beginSheet(sheet)
        defer { fixture.window.endSheet(sheet) }
        let presenter = RecordingLineBreakConversionPresenter(.convert)
        XCTAssertEqual(Support.convert(.softToHard, in: fixture, presenter: presenter).last, .refused(.busy))
        XCTAssertTrue(presenter.summaries.isEmpty)
    }

    func testConversionValidatesExactSourceAroundCombinedEdit() throws {
        let source = "😀e\u{301}\none\ntwo\r\n結尾"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let presenter = RecordingLineBreakConversionPresenter(.hold)
        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)
        fixture.model.reconcilesPublication = { $0.precomposedStringWithCanonicalMapping }
        presenter.answer(true)
        XCTAssertEqual(outcomes.last, .unverifiedWrite, "canonical equivalence is not exact source equality")
    }

    func testMarkedTextRefusesBeforeTheSheet() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(
            source: source,
            selection: NSRange(location: source.utf16.count, length: 0)
        )
        fixture.textView.setMarkedText(
            "ㄅ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: source.utf16.count, length: 0)
        )
        XCTAssertTrue(fixture.textView.hasMarkedText())
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        XCTAssertEqual(outcomes.last, .refused(.markedText))
        XCTAssertEqual(presenter.summaries, [], "no sheet during composition")
        XCTAssertTrue(fixture.textView.hasMarkedText(), "the composition is untouched")
        XCTAssertFalse(Support.viewText(fixture).contains("\\"))
    }

    func testAnEditWhileTheSheetIsOpenMakesApplyRefuse() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let presenter = RecordingLineBreakConversionPresenter(.hold)
        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)
        XCTAssertTrue(fixture.coordinator.isLineBreakConversionSheetOpen)

        // A second request while the sheet is open is refused, not stacked.
        Support.convert(.softToParagraphs, in: fixture, presenter: presenter, outcomes: outcomes)
        XCTAssertEqual(outcomes.outcomes, [.refused(.busy)])
        XCTAssertEqual(presenter.summaries.count, 1)

        // The document changes under the sheet, as a reload from disk would change it.
        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(fixture.model.source, "xone\ntwo")
        presenter.answer(true)

        XCTAssertEqual(outcomes.last, .refused(.staleSource))
        XCTAssertEqual(fixture.model.source, "xone\ntwo", "the plan for the old text is not written")
        XCTAssertFalse(fixture.coordinator.isLineBreakConversionSheetOpen)
        XCTAssertTrue(fixture.window.firstResponder === fixture.textView)
    }

    func testRejectedPublicationLeavesNoUndoStep() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        fixture.model.rejectsPublications = true
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        XCTAssertEqual(outcomes.last, .refused(.writeNotApplied))
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertEqual(Support.viewText(fixture), source)
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true, "a rejected write leaves no Undo step")
    }

    func testRejectedWriterActivationWritesNothing() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        fixture.model.rejectsWriterActivations = true
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        XCTAssertEqual(outcomes.last, .refused(.writerPreflightFailed))
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertEqual(fixture.model.publications, [])
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testWYSIWYGConvertsAndUndoesThroughTheSameWrite() throws {
        let source = "**one**\ntwo\nthree"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source, enableWYSIWYG: true)
        let revision = try XCTUnwrap(fixture.coordinator.currentInstalledSourceSnapshot).revision
        EditorReplaceBatchSpikeSupport.applyPresentation(
            source,
            selection: NSRange(location: source.utf16.count, length: 0),
            revision: revision,
            to: fixture.textView
        )
        let presenter = RecordingLineBreakConversionPresenter(.convert)

        let outcomes = Support.convert(.softToHard, in: fixture, presenter: presenter)

        let expected = "**one**\\\ntwo\\\nthree"
        XCTAssertEqual(Support.convertedCount(outcomes.last), 2)
        XCTAssertEqual(fixture.model.source, expected)
        XCTAssertEqual(Support.viewText(fixture), expected, "no projected text enters the source")
        fixture.textView.undoManager?.undo()
        XCTAssertEqual(fixture.model.source, source)
        XCTAssertEqual(Support.viewText(fixture), source)
    }
}

extension EditorLineBreakConversionTests {
    func testEachOperationsSelectorReachesTheEditorsCoordinator() throws {
        let source = "one\ntwo"
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        let presenter = RecordingLineBreakConversionPresenter(.cancel)
        fixture.coordinator.lineBreakConversionPresenter = presenter

        for operation in LineBreakConversionOperation.allCases {
            XCTAssertTrue(NSApplication.shared.sendAction(
                EditorCommandDispatcher.lineBreakConversionSelector(for: operation),
                to: fixture.textView,
                from: nil
            ))
        }
        XCTAssertEqual(presenter.summaries.map(\.operation), LineBreakConversionOperation.allCases)
        XCTAssertEqual(fixture.model.source, source)
    }

    func testDispatcherReachesOnlyTheFocusedEditorOfTheKeyWindow() throws {
        let source = "one\ntwo"
        var keyWindow: ReplaceDispatchKeyWindow?
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source) { frame in
            let window = ReplaceDispatchKeyWindow(
                contentRect: frame,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            keyWindow = window
            return window
        }
        let window = try XCTUnwrap(keyWindow)
        // Production's MarkdownTextView names its editor; the dispatcher takes only that one.
        fixture.textView.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        EditorSelectionProbe.keyWindowOverrideForTesting = { window }
        defer { EditorSelectionProbe.keyWindowOverrideForTesting = nil }
        let presenter = RecordingLineBreakConversionPresenter(.convert)
        fixture.coordinator.lineBreakConversionPresenter = presenter

        // Settings, a panel or a sheet is key: not this editor's window.
        window.isDesignatedKey = false
        XCTAssertFalse(EditorCommandDispatcher.performLineBreakConversion(.softToHard))
        // Key, but focus is elsewhere in the window (the sidebar or the preview).
        window.isDesignatedKey = true
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(EditorCommandDispatcher.performLineBreakConversion(.softToHard))
        XCTAssertEqual(presenter.summaries, [])
        XCTAssertEqual(fixture.model.source, source)

        XCTAssertTrue(window.makeFirstResponder(fixture.textView))
        XCTAssertTrue(EditorCommandDispatcher.performLineBreakConversion(.softToHard))
        XCTAssertEqual(presenter.summaries.map(\.operation), [.softToHard])
        XCTAssertEqual(fixture.model.source, "one\\\ntwo")
    }
}
