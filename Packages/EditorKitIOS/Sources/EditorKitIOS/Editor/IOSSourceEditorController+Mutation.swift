import MarkdownCore
import UIKit

extension IOSSourceEditorController {
    public func apply(_ edit: IOSAuthorizedEdit) -> IOSEditOutcome {
        if let reason = refusal(for: edit) { return .refused(reason) }
        guard let cur = installation else { return .refused(.unavailable) }
        if let beforeNativeMutation {
            isMutating = true
            beforeNativeMutation(self)
            isMutating = false
            if let reason = refusal(for: edit) { return .refused(reason) }
        }
        guard commit(edit.result, actionName: edit.undoActionName) else { return .refused(.invalidRange) }
        finishLocalMutation()
        return .applied(currentRevision(cur))
    }

    public func reveal(_ range: NSRange, expected: IOSDocumentRevision) -> Bool {
        guard isHostAlive, textView.isTextKit2, let cur = installation,
              cur.identity == expected.documentID, cur.session.version == expected.version,
              textView.markedTextRange == nil, !isMutating, range.fits(inUTF16Length: textView.textStorage.length)
        else { return false }
        setSelectionSilently(range)
        textView.scrollRangeToVisible(range)
        selectionGeneration &+= 1
        lastSelection = textView.selectedRange
        emitSnapshot()
        return true
    }

    public func undo() {
        performHistoryAction { $0.undo() }
    }

    public func redo() {
        performHistoryAction { $0.redo() }
    }

    private func performHistoryAction(_ action: (UndoManager) -> Void) {
        guard canUseHistory(), let undoManager = textView.undoManager else { return }
        action(undoManager)
    }

    func performOutdent() {
        _ = applyCommand(.insertTab(backwards: true), range: textView.selectedRange)
    }

    /// Returns true when the default insertion must not also run.
    func consumeReplacement(_ text: String, range: NSRange) -> Bool {
        if isMutating || isReconciling { return false }
        guard isHostAlive, let cur = installation, cur.canWrite else { return true }
        guard let cmd = MarkdownEditCommand(typedText: text, fileKind: cur.session.fileKind) else { return false }
        return applyCommand(cmd, range: range)
    }

    func applyCommand(_ command: MarkdownEditCommand, range: NSRange) -> Bool {
        guard isHostAlive, let cur = installation, cur.canWrite, textView.markedTextRange == nil, !isMutating,
              let result = MarkdownEditing.apply(
                  command, in: textView.textStorage, selection: range, fileKind: cur.session.fileKind,
                  afterTypingFence: typedFenceOpener.ends(at: range)
              ) else { return false }
        let name: String = switch command {
        case .insertNewline: "New Line"
        case let .insertTab(back): back ? "Outdent" : "Indent"
        case .type: "Typing"
        default: "Format"
        }
        _ = commit(result, actionName: name)
        finishLocalMutation()
        return true
    }

    func refusal(for edit: IOSAuthorizedEdit) -> IOSEditRefusal? {
        guard isHostAlive, textView.isTextKit2, let cur = installation else { return .unavailable }
        let src = textView.textStorage.mutableString
        if edit.bindingID != cur.bindingID { return .bindingChanged }
        if edit.baseRevision.documentID != cur.identity { return .documentChanged }
        if edit.baseRevision.version != cur.session.version
            || !ExactSourceText.matches(storage: src, source: cur.session.text) { return .sourceChanged }
        if edit.selectionGeneration != selectionGeneration { return .selectionChanged }
        if edit.accessGeneration != cur.accessGeneration { return .accessChanged }
        if !cur.canWrite { return .readOnly }
        if textView.markedTextRange != nil { return .markedText }
        if !isCommandFocused { return .notFocused }
        if isMutating || isReconciling { return .busy }
        return isValid(edit.result) ? nil : .invalidRange
    }

    private func finishLocalMutation() {
        publishCurrentText()
        selectionGeneration &+= 1
        lastSelection = textView.selectedRange
        coveredHighlightWindow = nil
        scheduleHighlight()
        emitSnapshot()
    }

    private func commit(_ result: MarkdownEditResult, actionName: String) -> Bool {
        if result.replacementString.isEmpty, result.replacementRange.length == 0 {
            guard result.newSelection.fits(inUTF16Length: textView.textStorage.length) else { return false }
            setSelectionSilently(result.newSelection)
            return true
        }
        guard isValid(result), let orig = textView.textStorage.mutableString.utf16Substring(result.replacementRange)
        else { return false }
        isMutating = true
        defer { isMutating = false }
        let inv = MarkdownEditResult(
            replacementRange: NSRange(result.replacementRange.location, (result.replacementString as NSString).length),
            replacementString: orig, newSelection: textView.selectedRange
        )
        textView.undoManager?.beginUndoGrouping()
        Self.applyUndoable(result, inverse: inv, in: textView, actionName: actionName)
        textView.undoManager?.endUndoGrouping()
        applyLineNumberChrome()
        return true
    }

    private static func applyUndoable(
        _ edit: MarkdownEditResult, inverse: MarkdownEditResult, in view: IOSMarkdownTextView, actionName: String
    ) {
        guard edit.replacementRange.fits(inUTF16Length: view.textStorage.length) else { return }
        view.undoManager?.registerUndo(withTarget: view) { target in
            MainActor.assumeIsolated {
                guard target.editor?.canUseHistory() == true else {
                    target.discardHistoryAfterReplay()
                    return
                }
                applyUndoable(inverse, inverse: edit, in: target, actionName: actionName)
            }
        }
        view.undoManager?.setActionName(actionName)
        view.suppressesUndoRegistration = true
        if view.textStorage.length == 0, let editor = view.editor {
            // An empty storage has no character whose font and colour the new text could inherit.
            view.textStorage.append(
                NSAttributedString(string: edit.replacementString, attributes: editor.baseAttributes)
            )
        } else {
            view.textStorage.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        }
        view.suppressesUndoRegistration = false
        view.selectedRange = edit.newSelection
        view.delegate?.textViewDidChange?(view)
    }

    private func isValid(_ result: MarkdownEditResult) -> Bool {
        let len = textView.textStorage.length
        let next = len - result.replacementRange.length + (result.replacementString as NSString).length
        return result.replacementRange.fits(inUTF16Length: len) && result.newSelection.fits(inUTF16Length: next)
    }

    func canUseHistory() -> Bool {
        isHostAlive && isCommandFocused && installation?.canWrite == true
            && textView.markedTextRange == nil && !isMutating && !isReconciling
    }

    func publishCurrentText() {
        guard let cur = installation else { return }
        let src = textView.textStorage.mutableString
        guard cur.canWrite else {
            restoreIfDiverged(cur.session)
            return
        }
        let current = ExactSourceText.nativeCopy(of: src) ?? textView.textStorage.string
        guard !ExactSourceText.matches(current, cur.session.text) else { return }
        cur.session.replaceTextFromAuthorizedEditor(current, refreshStatistics: false)
        scheduleStatisticsRefresh(for: cur.session)
    }

    func invalidateHost() {
        isHostAlive = false
        fenceInstallation(reactivate: false)
        let active = observations
        observations.removeAll()
        active.forEach { $0.cancel() }
    }

    func fenceInstallation(reactivate: Bool = true) {
        typedFenceOpener = TypedFenceOpener()
        if hasUncountedComposition, let session = installation?.session {
            scheduleStatisticsRefresh(for: session, force: true)
        }
        scheduler.cancel()
        cacheTrimmer.reset()
        presentationGeneration &+= 1
        presentationFloor = presentationGeneration
        if reactivate {
            scheduler.activate()
            coveredHighlightWindow = nil
            textView.undoManager?.removeAllActions()
            hadMarkedText = false
        }
    }

    public func installExternalReload(_ proposal: IOSDocumentReloadProposal) -> IOSDocumentReloadOutcome {
        guard isHostAlive, textView.isTextKit2, let cur = installation else { return .refused(.unavailable) }
        let src = textView.textStorage.mutableString
        if proposal.capturedRevision.documentID != cur.identity { return .refused(.documentChanged) }
        if proposal.accessGeneration != cur.accessGeneration { return .refused(.accessChanged) }
        guard proposal.capturedRevision.version == cur.session.version,
              ExactSourceText.matches(storage: src, source: cur.session.text) else { return .refused(.sourceChanged) }
        if textView.markedTextRange != nil || isMutating { return .deferred }
        if ExactSourceText.matches(storage: src, source: proposal.text) { return .installed(currentRevision(cur)) }
        replaceWholeBuffer(proposal.text) {
            cur.session.replaceTextFromAuthorizedEditor(proposal.text, refreshStatistics: false)
            cur.session.applyStatistics(proposal.statistics)
        }
        scheduleHighlight()
        emitSnapshot()
        return .installed(currentRevision(cur))
    }

    /// True while the text view must not take keyboard or composition input: no document,
    /// or one that is not writable (a conflict fence, a revoked grant, a transition).
    /// The editor's own writes do not come through `insertText` or `setMarkedText`.
    var refusesNativeInput: Bool {
        isHostAlive && !isMutating && !isReconciling && installation?.canWrite != true
    }

    /// Ends a composition whose next keystroke was refused. Dropping that input alone would
    /// leave the view marked with an input method that has moved on: highlighting, gutter
    /// chrome and statistics stay deferred, and edits are refused with `.markedText` after
    /// access returns. The session already holds the composing text, so it stays. A
    /// composition nobody types into is left alone: a reload that is deferred behind it
    /// applies when it ends.
    func endCompositionAfterRefusedInput() {
        guard textView.markedTextRange != nil, let session = installation?.session else { return }
        isReconciling = true
        textView.unmarkText()
        isReconciling = false
        restoreIfDiverged(session)
    }

    private func restoreIfDiverged(_ session: DocumentSession) {
        if !ExactSourceText.matches(storage: textView.textStorage.mutableString, source: session.text) {
            replaceWholeBuffer(session.text, deferUndoClearDuringReplay: true)
        }
    }

    func replaceWholeBuffer(
        _ text: String, resetSelection: Bool = false, deferUndoClearDuringReplay: Bool = false,
        afterWrite: () -> Void = {}
    ) {
        isReconciling = true
        defer { isReconciling = false }
        if textView.markedTextRange != nil { textView.unmarkText() }
        let sel = textView.selectedRange, storage = textView.textStorage
        textView.suppressesUndoRegistration = true
        storage.setAttributedString(NSAttributedString(string: text, attributes: baseAttributes))
        textView.suppressesUndoRegistration = false
        if deferUndoClearDuringReplay, let mgr = textView.undoManager, mgr.isUndoing || mgr.isRedoing {
            textView.discardHistoryAfterReplay()
        } else { textView.undoManager?.removeAllActions() }
        afterWrite()
        let len = storage.length
        setSelectionSilently(resetSelection ? NSRange(0, 0) : sel.clipped(toUTF16Length: len))
        selectionGeneration &+= 1
        lastSelection = textView.selectedRange
        coveredHighlightWindow = nil
        cacheTrimmer.reset()
        raisePresentationFloor()
        lineIndex = IOSSourceLineIndex(utf16: storage.mutableString)
        applyLineNumberChrome()
    }
}

/// High-water TextKit 2 tail cache trimmer so viewing EOF never slows edits above it.
@MainActor
final class IOSTextElementCacheTrimmer {
    private static let settleNs: UInt64 = 400_000_000, chunk = 32768, margin = 8192
    private var task: Task<Void, Never>?, highestCachedOffset = 0
    deinit { task?.cancel() }
    func reset() {
        task?.cancel()
        task = nil
        highestCachedOffset = 0
    }

    func visibleRangeDidChange(
        _ visible: NSRange, in textView: IOSMarkdownTextView, canTrim: @escaping () -> Bool
    ) {
        guard visible.location != NSNotFound else { return }
        let len = textView.textStorage.length, keep = min(len, NSMaxRange(visible) + max(visible.length, Self.margin))
        let selEnd = textView.selectedRange.location != NSNotFound ? NSMaxRange(textView.selectedRange) : 0
        highestCachedOffset = min(len, max(highestCachedOffset, keep, selEnd))
        task?.cancel()
        task = nil
        guard highestCachedOffset - keep >= Self.chunk else { return }
        task = Task { [weak self, weak textView] in
            try? await Task.sleep(nanoseconds: Self.settleNs)
            guard !Task.isCancelled, let self, let textView else { return }
            let storage = textView.textStorage
            var end = min(highestCachedOffset, storage.length)
            while !Task.isCancelled, canTrim(), textView.markedTextRange == nil, storage.editedMask.isEmpty {
                let len = storage.length, vis = IOSViewport.visibleUTF16Range(in: textView)
                let keep = min(len, NSMaxRange(vis) + max(vis.length, Self.margin))
                end = min(end, len)
                guard end > keep else {
                    highestCachedOffset = keep
                    return
                }
                let start = max(keep, end - Self.chunk), range = NSRange(start, end - start),
                    sel = textView.selectedRange
                if sel.location != NSNotFound, sel.fits(inUTF16Length: len) {
                    let para = storage.mutableString.paragraphRange(for: sel)
                    let lo = max(0, para.location - Self.margin), hi = min(len, NSMaxRange(para) + Self.margin)
                    if NSMaxRange(range) > lo, range.location < hi {
                        end = lo
                        continue
                    }
                }
                storage.beginEditing()
                storage.edited(.editedAttributes, range: range, changeInLength: 0)
                storage.endEditing()
                end = start
                highestCachedOffset = max(keep, end)
                if await (try? Task.sleep(nanoseconds: 1_000_000)) == nil { return }
            }
        }
    }
}
