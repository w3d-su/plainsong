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
/// runs, every later undoable change has been undone, so the run's range holds its text
/// again. A change that registers no undo breaks that (a Reload, or another document
/// installed in the same view), so the action removes the range only while it still holds
/// exactly the run's text, in the document the run was typed in.
@MainActor
final class EditorSourceEditTypingRun {
    private weak var textView: STTextView?
    private weak var undoManager: UndoManager?
    /// The document the run was typed in. The coordinator outlives its documents.
    private let installation: EditorDocumentBindingInstallation?
    let start: Int
    /// What the run has inserted: the text `start..<end` holds after its last write.
    private let text: NSMutableString
    /// The source revision after the run's last write. A write planned on another revision
    /// follows a change the run did not make, and starts a new run.
    private(set) var revision: Int
    private var isOpen = true

    init(
        textView: STTextView,
        installation: EditorDocumentBindingInstallation?,
        start: Int,
        text: String,
        revision: Int
    ) {
        self.textView = textView
        self.installation = installation
        self.start = start
        self.text = NSMutableString(string: text)
        self.revision = revision
    }

    var end: Int {
        start + text.length
    }

    var isEmpty: Bool {
        text.length == 0
    }

    /// Whether a write that replaces `range` continues the run: it replaces nothing but the
    /// end of what the run inserted, as typing on, or deleting back into, a typed word does.
    func isContinued(
        by range: NSRange,
        atRevision preWriteRevision: Int,
        in installation: EditorDocumentBindingInstallation?
    ) -> Bool {
        isOpen && installation == self.installation && preWriteRevision == revision
            && range.location >= start && range.location <= end && range.length == end - range.location
    }

    /// Records an applied write that continues the run. It changes only the run's end, so
    /// this costs the write's length, not the run's or the document's.
    func extend(replacing range: NSRange, with replacement: String, revision: Int) {
        text.replaceCharacters(
            in: NSRange(location: range.location - start, length: range.length),
            with: replacement
        )
        self.revision = revision
    }

    func close() {
        isOpen = false
    }

    /// Registers the run's one undo action. Returns false when the undo manager records
    /// nothing now: no action then removes the run's text, so no later write may join it.
    func registerUndo() -> Bool {
        guard let undoManager = textView?.undoManager, undoManager.isUndoRegistrationEnabled else { return false }
        self.undoManager = undoManager
        // The undo manager does not retain its target, so the handler holds the run.
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { [self] _ in
            MainActor.assumeIsolated {
                self.undo()
            }
        }
        undoManager.endUndoGrouping()
        return true
    }

    /// Takes back the undo action of a run whose text was all deleted again. It has nothing
    /// left to remove, and the next undo must reach the change before the run.
    func discard() {
        isOpen = false
        undoManager?.removeAllActions(withTarget: self)
    }

    /// Removes the run's text as a native replacement, which registers its own redo.
    private func undo() {
        isOpen = false
        guard let textView, !textView.hasMarkedText(),
              (textView.textDelegate as? MarkdownTextViewCoordinator)?.currentDocumentBindingInstallation
              == installation,
              let storage = MarkdownTextView.textStorage(of: textView)
        else { return }
        let range = NSRange(location: start, length: text.length)
        guard range.length > 0, range.location <= storage.length,
              range.length <= storage.length - range.location,
              ExactSourceText.matches((storage.string as NSString).substring(with: range), text as String)
        else { return }
        textView.replaceCharacters(in: range, with: "")
    }
}

/// The one native write of a source edit, for the typing run to record once the observed
/// source proves the write applied.
private struct EditorSourceEditWrite {
    let preWriteRevision: Int
    let installation: EditorDocumentBindingInstallation?
    /// The open run the write continues.
    let continuedRun: EditorSourceEditTypingRun?
    /// An insertion that starts a run if it is applied.
    let startsRun: Bool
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
        guard Self.isSourceRange(request.range, within: text.length),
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
        var write: EditorSourceEditWrite?
        let opened = performPreflightedTextMutation(in: textView) {
            // As in Replace: preflight can advance the revision of an unchanged source.
            write = currentInstalledSourceSnapshot.map {
                insertSourceEdit(request, preWriteSource: source, preWriteRevision: $0.revision, in: textView)
            }
        }
        guard opened, let write else {
            return .refused(.writerPreflightFailed)
        }
        guard let observed = currentInstalledSourceSnapshot else {
            endSourceEditTypingRun()
            return .unverifiedWrite
        }
        if observed.revision > write.preWriteRevision, ExactSourceText.matches(observed.source, planned) {
            recordSourceEditTypingRun(write, request: request, revision: observed.revision, in: textView)
            return .applied(revision: observed.revision)
        }
        // Only an applied write belongs to a run: a refused or rejected one changed nothing,
        // and where an unverified one put its text is not known.
        endSourceEditTypingRun()
        if observed.revision == write.preWriteRevision, ExactSourceText.matches(observed.source, source) {
            return .refused(.writeNotApplied)
        }
        return .unverifiedWrite
    }

    /// Whether `range` lies in a source of `length` UTF-16 units. A range read from the
    /// bridge can lie near `Int.max`, where `NSMaxRange`'s unsigned sum wraps negative.
    private static func isSourceRange(_ range: NSRange, within length: Int) -> Bool {
        range.location >= 0 && range.length >= 0
            && range.location <= length && range.length <= length - range.location
    }

    /// The one native edit, inside the writer-authorized closure. An insertion, or a change
    /// at the end of the current run, is written without a native undo step and belongs to
    /// the run's. Anything else is its own native step, as a single Replace is, and so is an
    /// edit that asks to be one. An edit that starts a step continues no run.
    private func insertSourceEdit(
        _ request: EditorSourceEditRequest,
        preWriteSource: String,
        preWriteRevision: Int,
        in textView: STTextView
    ) -> EditorSourceEditWrite {
        editingBehaviorGuard.isApplying = true
        defer { editingBehaviorGuard.isApplying = false }
        let installation = currentDocumentBindingInstallation
        let grouping = request.undoGrouping
        let continued = grouping == .typing ? sourceEditTypingRun.flatMap {
            $0.isContinued(by: request.range, atRevision: preWriteRevision, in: installation) ? $0 : nil
        } : nil
        if continued == nil {
            endSourceEditTypingRun()
        }
        let write = EditorSourceEditWrite(
            preWriteRevision: preWriteRevision,
            installation: installation,
            continuedRun: continued,
            startsRun: continued == nil && grouping != .ownStep
                && request.range.length == 0 && !request.replacement.isEmpty
        )
        guard continued != nil || write.startsRun else {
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
            return write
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
        return write
    }

    /// Records an applied write in the run it continues or starts.
    private func recordSourceEditTypingRun(
        _ write: EditorSourceEditWrite,
        request: EditorSourceEditRequest,
        revision: Int,
        in textView: STTextView
    ) {
        if let run = write.continuedRun {
            run.extend(replacing: request.range, with: request.replacement, revision: revision)
            if run.isEmpty {
                run.discard()
                sourceEditTypingRun = nil
            }
        } else if write.startsRun {
            let run = EditorSourceEditTypingRun(
                textView: textView,
                installation: write.installation,
                start: request.range.location,
                text: request.replacement,
                revision: revision
            )
            sourceEditTypingRun = run.registerUndo() ? run : nil
        }
    }

    private func endSourceEditTypingRun() {
        sourceEditTypingRun?.close()
        sourceEditTypingRun = nil
    }
}
