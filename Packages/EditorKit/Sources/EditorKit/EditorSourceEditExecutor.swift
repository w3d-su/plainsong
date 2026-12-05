import AppKit
import MarkdownCore
import STTextView

/// A run of consecutive insertions written from outside the editor, kept as one undo step
/// the way a typed word is one (`docs/preview-text-editing-design.md` §7 D3).
///
/// STTextView joins typing into one undo group only during its own key event, so a write
/// with an explicit range is a step of its own. A run's writes therefore register no native
/// undo. The run registers one action, when its first write is applied, that removes
/// everything the run has inserted by then. Undo is last in, first out: when that action
/// runs, every later change has been undone, so the run's range holds its text again.
@MainActor
final class EditorSourceEditTypingRun {
    private weak var textView: STTextView?
    /// The document the run was typed in. The coordinator outlives its documents.
    private let installation: EditorDocumentBindingInstallation?
    let start: Int
    private(set) var end: Int
    /// The source revision after the run's last write. A write planned on another revision
    /// follows a change the run did not make, and starts a new run.
    private(set) var revision: Int
    private var isOpen = true

    init(
        textView: STTextView,
        installation: EditorDocumentBindingInstallation?,
        start: Int,
        end: Int,
        revision: Int
    ) {
        self.textView = textView
        self.installation = installation
        self.start = start
        self.end = end
        self.revision = revision
    }

    /// Whether a write that replaces `range` continues the run: it replaces nothing but the
    /// end of what the run inserted, as typing on, or deleting back into, a typed word does.
    func isContinued(
        by range: NSRange,
        atRevision preWriteRevision: Int,
        in installation: EditorDocumentBindingInstallation?
    ) -> Bool {
        isOpen && installation == self.installation && preWriteRevision == revision
            && range.location >= start && NSMaxRange(range) == end
    }

    func extend(replacing range: NSRange, withLength length: Int, revision: Int) {
        end = range.location + length
        self.revision = revision
    }

    func close() {
        isOpen = false
    }

    func registerUndo() {
        guard let undoManager = textView?.undoManager, undoManager.isUndoRegistrationEnabled else { return }
        // The undo manager does not retain its target, so the handler holds the run.
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { [self] _ in
            MainActor.assumeIsolated {
                self.undo()
            }
        }
        undoManager.endUndoGrouping()
    }

    /// Removes the run's text as a native replacement, which registers its own redo.
    private func undo() {
        isOpen = false
        guard let textView, end > start else { return }
        textView.replaceCharacters(in: NSRange(location: start, length: end - start), with: "")
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    /// Applies one source edit planned outside the editor, in the same synchronous turn:
    /// validation against the installed revision, App's commit decision, the
    /// writer-authorized native insert, and the observed result.
    func performSourceEdit(
        _ request: EditorSourceEditRequest,
        authorization: EditorReplaceAuthorization,
        in textView: STTextView
    ) -> EditorSourceEditOutcome {
        if textView.hasMarkedText() {
            return .refused(.markedText)
        }
        guard request.documentIdentity == currentDocumentIdentity else {
            return .refused(.staleIdentity)
        }
        let source = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        guard let snapshot = currentInstalledSourceSnapshot,
              request.sourceRevision == snapshot.revision,
              ExactSourceText.matches(source, snapshot.source)
        else {
            return .refused(.staleRevision)
        }
        let text = source as NSString
        guard request.range.location >= 0, request.range.length >= 0,
              NSMaxRange(request.range) <= text.length,
              ExactSourceText.matches(text.substring(with: request.range), request.expected)
        else {
            return .refused(.rangeMismatch)
        }
        guard authorization.allowsCommit() else {
            return .refused(.unauthorized)
        }
        guard isReplaceRangeRevealed(request.range, in: textView) else {
            return .refused(.rangeNotRevealed)
        }

        let planned = text.replacingCharacters(in: request.range, with: request.replacement)
        let opened = performPreflightedTextMutation(in: textView) {
            insertSourceEdit(request, preWriteSource: source, preWriteRevision: snapshot.revision, in: textView)
        }
        guard opened else {
            return .refused(.writerPreflightFailed)
        }
        guard let observed = currentInstalledSourceSnapshot else {
            sourceEditTypingRun = nil
            return .unverifiedWrite
        }
        if observed.revision > snapshot.revision, ExactSourceText.matches(observed.source, planned) {
            return .applied(revision: observed.revision)
        }
        sourceEditTypingRun?.close()
        sourceEditTypingRun = nil
        if observed.revision == snapshot.revision, ExactSourceText.matches(observed.source, source) {
            return .refused(.writeNotApplied)
        }
        return .unverifiedWrite
    }

    /// The one native edit, inside the writer-authorized closure. An insertion, or a change
    /// at the end of the current run, is written without a native undo step and belongs to
    /// the run's. Anything else is its own native step, as a single Replace is.
    private func insertSourceEdit(
        _ request: EditorSourceEditRequest,
        preWriteSource: String,
        preWriteRevision: Int,
        in textView: STTextView
    ) {
        editingBehaviorGuard.isApplying = true
        defer { editingBehaviorGuard.isApplying = false }
        let length = (request.replacement as NSString).length
        let installation = currentDocumentBindingInstallation
        let continued = sourceEditTypingRun.flatMap {
            $0.isContinued(by: request.range, atRevision: preWriteRevision, in: installation) ? $0 : nil
        }
        let startsRun = continued == nil && request.range.length == 0 && length > 0
        guard continued != nil || startsRun else {
            sourceEditTypingRun?.close()
            sourceEditTypingRun = nil
            textView.breakUndoCoalescing()
            // A write whose publication is rejected leaves no undo step.
            EditorReplaceRejectedWriteUndo(
                textView: textView,
                coordinator: self,
                preWriteSource: preWriteSource,
                preWriteRevision: preWriteRevision
            ).guarding {
                textView.insertText(request.replacement, replacementRange: request.range)
            }
            textView.breakUndoCoalescing()
            return
        }

        textView.breakUndoCoalescing()
        let undoManager = textView.undoManager
        let registersUndo = undoManager?.isUndoRegistrationEnabled == true
        if registersUndo {
            undoManager?.disableUndoRegistration()
        }
        textView.insertText(request.replacement, replacementRange: request.range)
        if registersUndo {
            undoManager?.enableUndoRegistration()
        }
        // Only an applied write belongs to a run: a refused or rejected one changed nothing.
        guard let revision = currentInstalledSourceSnapshot?.revision, revision > preWriteRevision else {
            return
        }
        if let continued {
            continued.extend(replacing: request.range, withLength: length, revision: revision)
        } else {
            sourceEditTypingRun?.close()
            let run = EditorSourceEditTypingRun(
                textView: textView,
                installation: installation,
                start: request.range.location,
                end: request.range.location + length,
                revision: revision
            )
            sourceEditTypingRun = run
            run.registerUndo()
        }
    }
}
