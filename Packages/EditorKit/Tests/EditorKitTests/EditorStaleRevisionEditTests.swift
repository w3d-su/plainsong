import AppKit
@testable import EditorKit
import STTextView
import XCTest

/// App's revision can move on before SwiftUI updates the view. An edit that arrives in
/// between keeps the history if the text is the same, and is refused whole if it is not.
@MainActor
final class EditorStaleRevisionEditTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    // MARK: Undo and Redo

    /// Rename and Move release the writer and advance the revision without new text.
    func testUndoAndRedoWorkBeforeTheViewSeesTheRenamedRevision() throws {
        let fixture = try makeFixture()
        let history = try XCTUnwrap(fixture.textView.undoManager)
        let steps: [(action: () -> Void, expected: String)] = [
            (history.undo, "One two"), (history.undo, "one two"),
            (history.redo, "One two"), (history.redo, "One Two"),
        ]
        for step in steps {
            rename(fixture)
            step.action()
            XCTAssertEqual(fixture.model.source, step.expected)
            XCTAssertEqual(fixture.textView.text, step.expected)
        }
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)
    }

    func testUndoOfAPasteAtEveryCaretWorksBeforeTheViewSeesTheRenamedRevision() throws {
        let fixture = try makeFixture()
        let history = try XCTUnwrap(fixture.textView.undoManager)
        try setCarets([0, 3, 7], in: fixture.textView)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("🧪", forType: .string))
        XCTAssertTrue(fixture.textView.readSelection(from: pasteboard, type: .string))
        XCTAssertEqual(fixture.model.source, "🧪One🧪 Two🧪")

        while history.canUndo {
            rename(fixture)
            history.undo()
            XCTAssertEqual(fixture.textView.text, fixture.model.source)
        }
        XCTAssertEqual(fixture.model.source, "one two")
    }

    /// The text is compared only for a revision the view has not seen.
    func testUndoAtTheCurrentRevisionDoesNotCompareTheText() throws {
        let fixture = try makeFixture()
        let history = try XCTUnwrap(fixture.textView.undoManager)
        fixture.model.activeWriterInstallation = nil
        let comparisons = fixture.model.fullSourceComparisons
        history.undo()
        history.redo()
        fixture.textView.insertText("!", replacementRange: NSRange(location: 7, length: 0))
        XCTAssertEqual(fixture.model.source, "One Two!")
        XCTAssertEqual(fixture.model.fullSourceComparisons, comparisons)
    }

    // MARK: Word-case commands

    func testWordCaseCommandsWorkBeforeTheViewSeesTheRenamedRevision() throws {
        for (command, expected) in zip(WordCase.allCases, ["One Two", "One two", "One TWO"]) {
            let fixture = try makeFixture()
            let history = try XCTUnwrap(fixture.textView.undoManager)
            fixture.textView.textSelection = NSRange(location: 5, length: 0)
            rename(fixture)
            command.run(in: fixture.textView)
            XCTAssertEqual(fixture.model.source, expected, "\(command)")
            XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 4, length: 3), "\(command)")
            for expected in ["One Two", "One two", "one two"] {
                history.undo()
                XCTAssertEqual(fixture.model.source, expected, "\(command)")
            }
        }
    }

    func testRefusedWordCaseCommandsKeepTheHistory() throws {
        for command in WordCase.allCases {
            let fixture = try makeFixture()
            let history = try XCTUnwrap(fixture.textView.undoManager)
            fixture.textView.textSelection = NSRange(location: 4, length: 3)
            for refusesActivation in [true, false] {
                fixture.model.rejectsWriterActivations = refusesActivation
                fixture.model.rejectsPublications = !refusesActivation
                command.run(in: fixture.textView)
                XCTAssertEqual(fixture.textView.text, "One Two", "\(command)")
                XCTAssertEqual(fixture.model.source, "One Two", "\(command)")
            }
            fixture.model.rejectsPublications = false
            for expected in ["One two", "one two"] {
                history.undo()
                XCTAssertEqual(fixture.model.source, expected, "\(command)")
            }
        }
    }

    /// The command used to select the word's old range in the source it had just installed.
    func testStaleViewRefusesWordCaseCommandsAndKeepsTheSelectionInBounds() throws {
        for current in ["peer 🖋 One Two", "ab"] {
            for command in WordCase.allCases {
                let fixture = try makeFixture()
                fixture.textView.textSelection = NSRange(location: 4, length: 3)
                fixture.model.source = current
                fixture.model.revision += 1
                command.run(in: fixture.textView)

                XCTAssertEqual(fixture.model.source, current, "\(command)")
                XCTAssertEqual(fixture.textView.text, current, "\(command)")
                XCTAssertEqual(
                    fixture.textView.selectedRange(),
                    NSRange(location: 4, length: 3).clamped(toLength: (current as NSString).length),
                    "\(command)"
                )
            }
        }
    }

    func testWordCaseCommandsDoNotTakeTheWriterForAReadOnlyView() throws {
        let fixture = try makeFixture()
        fixture.model.activeWriterInstallation = nil
        fixture.textView.isEditable = false
        for command in WordCase.allCases {
            command.run(in: fixture.textView)
        }
        XCTAssertNil(fixture.model.activeWriterInstallation)
        XCTAssertEqual(fixture.model.source, "One Two")
    }

    // MARK: Several carets after a cancelled composition

    /// The first caret used to install App's newer source, by a merge or a refusal, and
    /// the other carets were then written at their old offsets there.
    func testStaleViewRefusesTypingAndDeletionAtEveryCaretAfterACancelledComposition() throws {
        for current in ["peer 🖋 One Two", "One Two three", "ab"] {
            for deletes in [false, true] {
                let fixture = try makeFixtureWithCancelledComposition(at: [1, 3, 7], current: current)
                if deletes {
                    fixture.textView.deleteBackward(nil)
                } else {
                    fixture.textView.insertText("X", replacementRange: .notFound)
                }
                XCTAssertEqual(fixture.model.source, current)
                XCTAssertEqual(fixture.textView.text, current)
                XCTAssertFalse(fixture.coordinator.isSourceSynchronizationPending)
            }
        }
    }

    func testTypingReachesEveryCaretAfterACancelledCompositionWhenTheTextIsTheSame() throws {
        let fixture = try makeFixtureWithCancelledComposition(at: [0, 3, 7], current: "One Two")
        fixture.textView.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(fixture.model.source, "XOneX TwoX")
        XCTAssertEqual(fixture.textView.text, "XOneX TwoX")
    }

    func testTypingAtOneCaretAfterACancelledCompositionStillMerges() throws {
        let fixture = try makeFixtureWithCancelledComposition(at: [7], current: "peer One Two")
        fixture.textView.insertText("X", replacementRange: .notFound)
        XCTAssertEqual(fixture.model.source, "peer One TwoX")
        XCTAssertEqual(fixture.textView.text, "peer One TwoX")
    }

    /// A commit is one replacement, however many carets there were when it began.
    func testCompositionStartedAtSeveralCaretsStillMergesItsCommit() throws {
        for replacementRange in [NSRange.notFound, NSRange(location: 7, length: 0)] {
            let fixture = try makeFixture()
            fixture.model.reconcilesStaleBases = true
            try setCarets([0, 3, 7], in: fixture.textView)
            compose(in: fixture.textView)
            fixture.model.source = "peer One Two"
            fixture.model.revision += 1
            fixture.textView.insertText("注", replacementRange: replacementRange)
            XCTAssertEqual(fixture.model.source, "peer One Two注")
            XCTAssertEqual(fixture.textView.text, "peer One Two注")
        }
    }

    // MARK: Support

    private enum WordCase: CaseIterable {
        case capitalize, lowercase, uppercase

        @MainActor
        func run(in view: MarkdownSTTextView) {
            switch self {
            case .capitalize: view.capitalizeWord(nil)
            case .lowercase: view.lowercaseWord(nil)
            case .uppercase: view.uppercaseWord(nil)
            }
        }
    }

    private func makeFixture() throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one two")
        fixture.model.requiresActiveWriter = true
        fixture.textView.insertText("O", replacementRange: NSRange(location: 0, length: 1))
        fixture.textView.insertText("T", replacementRange: NSRange(location: 4, length: 1))
        XCTAssertEqual(fixture.model.source, "One Two")
        return fixture
    }

    private func rename(_ fixture: Fixture) {
        fixture.model.activeWriterInstallation = nil
        fixture.model.revision += 1
    }

    private func makeFixtureWithCancelledComposition(at carets: [Int], current: String) throws -> Fixture {
        let fixture = try makeFixture()
        fixture.model.reconcilesStaleBases = true
        try setCarets(carets, in: fixture.textView)
        compose(in: fixture.textView)
        fixture.model.source = current
        fixture.model.revision += 1
        fixture.textView.unmarkText()
        XCTAssertEqual(fixture.textView.text, "One Two")
        XCTAssertTrue(fixture.coordinator.isSourceSynchronizationPending)
        return fixture
    }

    private func compose(in view: MarkdownSTTextView) {
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
        view.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
    }

    private func setCarets(_ offsets: [Int], in view: MarkdownSTTextView) throws {
        view.textLayoutManager.textSelections = try offsets.map { offset in
            let range = NSRange(location: offset, length: 0)
            let textRange = try XCTUnwrap(NSTextRange(range, in: view.textContentManager))
            return NSTextSelection(range: textRange, affinity: .downstream, granularity: .character)
        }
    }
}
