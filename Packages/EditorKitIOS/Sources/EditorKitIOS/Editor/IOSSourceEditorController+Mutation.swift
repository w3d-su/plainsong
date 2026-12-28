import MarkdownCore
import UIKit

extension IOSSourceEditorController {
    // MARK: - Authorized Mutation & History

    public func apply(_ edit: IOSAuthorizedEdit) -> IOSEditOutcome {
        if let refusal = refusal(for: edit) { return .refused(refusal) }
        guard let installation else { return .refused(.unavailable) }
        if let beforeNativeMutation {
            isMutating = true
            beforeNativeMutation(self)
            isMutating = false
            if let refusal = refusal(for: edit) { return .refused(refusal) }
        }
        guard commit(edit.result, actionName: edit.undoActionName, exact: true) else {
            return .refused(.invalidRange)
        }
        finishLocalMutation()
        return .applied(currentRevision(installation))
    }

    public func reveal(_ range: NSRange, expected: IOSDocumentRevision) -> Bool {
        guard isHostAlive, textView.isTextKit2, let installation,
              installation.identity == expected.documentID,
              installation.session.version == expected.version,
              textView.markedTextRange == nil, !isMutating,
              range.fits(inUTF16Length: textView.textStorage.length)
        else { return false }
        isAdjustingSelection = true
        textView.selectedRange = range
        textView.scrollRangeToVisible(range)
        isAdjustingSelection = false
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
        guard isHostAlive, let installation, installation.canWrite,
              textView.markedTextRange == nil, !isMutating,
              let result = MarkdownEditing.apply(
                  .insertTab(backwards: true), in: textView.textStorage,
                  selection: textView.selectedRange, fileKind: installation.session.fileKind
              )
        else { return }
        _ = commit(result, actionName: "Outdent")
        finishLocalMutation()
    }

    /// Returns true when the default insertion must not also run.
    func consumeReplacement(_ text: String, range: NSRange) -> Bool {
        if isMutating || isReconciling { return false }
        guard isHostAlive, let installation, installation.canWrite else { return true }
        guard textView.markedTextRange == nil,
              let command = MarkdownEditCommand(typedText: text, fileKind: installation.session.fileKind),
              let result = MarkdownEditing.apply(
                  command, in: textView.textStorage, selection: range, fileKind: installation.session.fileKind
              )
        else { return false }
        _ = commit(result, actionName: command.undoActionName)
        finishLocalMutation()
        return true
    }

    func refusal(for edit: IOSAuthorizedEdit) -> IOSEditRefusal? {
        guard isHostAlive, textView.isTextKit2, let installation else { return .unavailable }
        if edit.bindingID != installation.bindingID { return .bindingChanged }
        if edit.baseRevision.documentID != installation.identity { return .documentChanged }
        if edit.baseRevision.version != installation.session.version
            || !ExactSourceText.matches(storage: textView.textStorage.mutableString, source: installation.session.text)
        { return .sourceChanged }
        if edit.selectionGeneration != selectionGeneration { return .selectionChanged }
        if edit.accessGeneration != installation.accessGeneration { return .accessChanged }
        if !installation.canWrite { return .readOnly }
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

    private func commit(_ result: MarkdownEditResult, actionName: String, exact: Bool = false) -> Bool {
        if result.replacementString.isEmpty, result.replacementRange.length == 0 {
            guard result.newSelection.fits(inUTF16Length: textView.textStorage.length) else { return false }
            isAdjustingSelection = true
            textView.selectedRange = result.newSelection
            isAdjustingSelection = false
            return true
        }
        guard isValid(result) else { return false }
        isMutating = true
        defer { isMutating = false }
        let applied = exact
            ? IOSNativeTextMutation.replaceExactly(result, in: textView, actionName: actionName)
            : IOSNativeTextMutation.replaceAsInput(result, in: textView, actionName: actionName)
        if applied { applyLineNumberChrome() }
        return applied
    }

    private func isValid(_ result: MarkdownEditResult) -> Bool {
        let length = textView.textStorage.length
        guard result.replacementRange.fits(inUTF16Length: length) else { return false }
        return result.newSelection.fits(
            inUTF16Length: length - result.replacementRange.length + (result.replacementString as NSString).length
        )
    }

    func canUseHistory() -> Bool {
        isHostAlive && isCommandFocused && installation?.canWrite == true
            && textView.markedTextRange == nil && !isMutating && !isReconciling
    }

    func publishCurrentText() {
        guard let installation else { return }
        guard installation.canWrite else {
            restoreSessionTextAfterRefusedNativeEdit(installation.session)
            return
        }
        let current = nativeSourceText()
        guard !ExactSourceText.matches(current, installation.session.text) else { return }
        installation.session.replaceTextFromAuthorizedEditor(current, refreshStatistics: false)
        scheduleStatisticsRefresh(for: installation.session)
    }

    // MARK: - Reconciliation & Write Guard

    func invalidateHost() {
        isHostAlive = false
        countStatisticsAfterComposition()
        scheduler.cancel()
        cacheTrimmer.reset()
        presentationGeneration &+= 1
        presentationFloor = presentationGeneration
        let active = observations
        observations.removeAll()
        active.forEach { $0.cancel() }
    }

    func fenceInstallation() {
        countStatisticsAfterComposition()
        scheduler.cancel()
        scheduler.activate()
        cacheTrimmer.reset()
        coveredHighlightWindow = nil
        presentationGeneration &+= 1
        presentationFloor = presentationGeneration
        textView.undoManager?.removeAllActions()
        hadMarkedText = false
    }

    public func installExternalReload(_ proposal: IOSDocumentReloadProposal) -> IOSDocumentReloadOutcome {
        guard isHostAlive, textView.isTextKit2, let installation else { return .refused(.unavailable) }
        if proposal.capturedRevision.documentID != installation.identity { return .refused(.documentChanged) }
        if proposal.accessGeneration != installation.accessGeneration { return .refused(.accessChanged) }
        guard proposal.capturedRevision.version == installation.session.version,
              ExactSourceText.matches(storage: textView.textStorage.mutableString, source: installation.session.text)
        else { return .refused(.sourceChanged) }
        if textView.markedTextRange != nil || isMutating { return .deferred }
        if ExactSourceText.matches(storage: textView.textStorage.mutableString, source: proposal.text) {
            return .installed(currentRevision(installation))
        }
        replaceWholeBuffer(proposal.text, deferringUndoClearDuringReplay: false) {
            installation.session.replaceTextFromAuthorizedEditor(proposal.text, refreshStatistics: false)
            installation.session.applyStatistics(proposal.statistics)
        }
        scheduleHighlight()
        emitSnapshot()
        return .installed(currentRevision(installation))
    }

    func nativeSourceText() -> String {
        ExactSourceText.nativeCopy(of: textView.textStorage.mutableString) ?? textView.textStorage.string
    }

    var refusesNativeInput: Bool {
        isHostAlive && !isMutating && !isReconciling && installation?.canWrite != true
    }

    func restoreSessionTextAfterRefusedNativeEdit(_ session: DocumentSession) {
        let storage = textView.textStorage.mutableString
        guard !ExactSourceText.matches(storage: storage, source: session.text) else { return }
        replaceWholeBuffer(session.text, deferringUndoClearDuringReplay: true, afterWrite: {})
    }

    func endCompositionAfterRefusedInput() {
        guard textView.markedTextRange != nil, let session = installation?.session else { return }
        isReconciling = true
        textView.unmarkText()
        isReconciling = false
        restoreSessionTextAfterRefusedNativeEdit(session)
    }

    private func replaceWholeBuffer(
        _ text: String,
        deferringUndoClearDuringReplay: Bool,
        afterWrite: () -> Void
    ) {
        isReconciling = true
        defer { isReconciling = false }
        if textView.markedTextRange != nil { textView.unmarkText() }
        let selected = textView.selectedRange
        IOSNativeTextMutation.replaceBufferWithoutUndo(text, in: textView)
        if deferringUndoClearDuringReplay,
           let manager = textView.undoManager, manager.isUndoing || manager.isRedoing
        {
            textView.discardHistoryAfterReplay()
        } else {
            textView.undoManager?.removeAllActions()
        }
        afterWrite()
        isAdjustingSelection = true
        textView.selectedRange = IOSTextRanges.clamped(selected, length: textView.textStorage.length)
        isAdjustingSelection = false
        selectionGeneration &+= 1
        lastSelection = textView.selectedRange
        coveredHighlightWindow = nil
        cacheTrimmer.reset()
        raisePresentationFloor()
        IOSHighlightPresenter.clearOwnedAttributes(
            in: NSRange(location: 0, length: textView.textStorage.length), of: textView, theme: theme
        )
        rebuildLineIndex()
    }
}

enum IOSNativeTextMutation {
    @MainActor
    static func replaceAsInput(_ edit: MarkdownEditResult, in textView: UITextView, actionName: String) -> Bool {
        guard let range = IOSTextRanges.textRange(for: edit.replacementRange, in: textView) else { return false }
        let undoManager = textView.undoManager
        undoManager?.beginUndoGrouping()
        textView.replace(range, withText: edit.replacementString)
        if let selection = IOSTextRanges.textRange(for: edit.newSelection, in: textView) {
            textView.selectedTextRange = selection
        }
        undoManager?.setActionName(actionName)
        undoManager?.endUndoGrouping()
        return true
    }

    @MainActor
    static func replaceExactly(
        _ edit: MarkdownEditResult, in textView: IOSMarkdownTextView, actionName: String
    ) -> Bool {
        guard let original = IOSTextRanges.substring(
            textView.textStorage.mutableString, range: edit.replacementRange
        ) else { return false }
        let inverse = MarkdownEditResult(
            replacementRange: NSRange(
                location: edit.replacementRange.location,
                length: (edit.replacementString as NSString).length
            ),
            replacementString: original,
            newSelection: textView.selectedRange
        )
        let undoManager = textView.undoManager
        undoManager?.beginUndoGrouping()
        apply(edit, inverse: inverse, in: textView, actionName: actionName)
        undoManager?.endUndoGrouping()
        return true
    }

    @MainActor
    private static func apply(
        _ edit: MarkdownEditResult, inverse: MarkdownEditResult, in textView: IOSMarkdownTextView, actionName: String
    ) {
        guard edit.replacementRange.fits(inUTF16Length: textView.textStorage.length) else { return }
        let undoManager = textView.undoManager
        undoManager?.registerUndo(withTarget: textView) { view in
            MainActor.assumeIsolated {
                guard view.editor?.canUseHistory() == true else {
                    view.discardHistoryAfterReplay()
                    return
                }
                apply(inverse, inverse: edit, in: view, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
        textView.suppressesUndoRegistration = true
        textView.textStorage.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        textView.suppressesUndoRegistration = false
        textView.selectedRange = edit.newSelection
        textView.delegate?.textViewDidChange?(textView)
    }

    @MainActor
    static func replaceBufferWithoutUndo(_ text: String, in textView: UITextView) {
        let markdownView = textView as? IOSMarkdownTextView
        markdownView?.suppressesUndoRegistration = true
        let storage = textView.textStorage
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        markdownView?.suppressesUndoRegistration = false
    }
}

/// High-water TextKit 2 tail cache trimmer so viewing EOF never slows edits above it.
@MainActor
final class IOSTextElementCacheTrimmer {
    private static let settleNanoseconds: UInt64 = 400_000_000
    private static let chunkLength = 32768

    private var task: Task<Void, Never>?
    private var highestCachedOffset = 0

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
        let length = textView.textStorage.length
        let keepEnd = min(length, NSMaxRange(visible) + max(visible.length, 8192))
        let selEnd = textView.selectedRange.location != NSNotFound ? NSMaxRange(textView.selectedRange) : 0
        highestCachedOffset = min(length, max(highestCachedOffset, keepEnd, selEnd))
        guard highestCachedOffset - keepEnd >= Self.chunkLength else {
            task?.cancel()
            task = nil
            return
        }
        task?.cancel()
        task = Task { [weak self, weak textView] in
            do {
                try await Task.sleep(nanoseconds: Self.settleNanoseconds)
                guard let self, let textView else { return }
                var end = min(highestCachedOffset, textView.textStorage.length)
                while canTrim(), textView.markedTextRange == nil, textView.textStorage.editedMask.isEmpty {
                    let liveLen = textView.textStorage.length
                    let liveVis = IOSViewport.visibleUTF16Range(in: textView)
                    let liveKeep = min(liveLen, NSMaxRange(liveVis) + max(liveVis.length, 8192))
                    end = min(end, liveLen)
                    guard end > liveKeep else {
                        highestCachedOffset = liveKeep
                        return
                    }
                    let chunk = NSRange(location: max(liveKeep, end - Self.chunkLength), length: 0)
                    let range = NSRange(location: chunk.location, length: end - chunk.location)
                    let sel = textView.selectedRange
                    if sel.location != NSNotFound, sel.fits(inUTF16Length: liveLen) {
                        let para = textView.textStorage.mutableString.paragraphRange(for: sel)
                        if NSMaxRange(range) > max(0, para.location - 8192),
                           range.location < min(liveLen, NSMaxRange(para) + 8192)
                        {
                            end = max(0, para.location - 8192)
                            continue
                        }
                    }
                    textView.textStorage.beginEditing()
                    textView.textStorage.edited(.editedAttributes, range: range, changeInLength: 0)
                    textView.textStorage.endEditing()
                    end = range.location
                    highestCachedOffset = max(liveKeep, end)
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            } catch {}
        }
    }
}
