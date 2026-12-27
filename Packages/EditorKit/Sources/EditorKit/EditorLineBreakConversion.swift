import AppKit
import MarkdownCore
import STTextView

/// Why a Format ▸ Line Breaks conversion wrote nothing.
public enum EditorLineBreakConversionRefusal: Error, Equatable, Sendable {
    /// The editor has IME marked text; composition is read live at the command boundary.
    case markedText
    /// Another editor change is being applied, or a conversion sheet is already open.
    case busy
    /// The editor has no installed document to convert.
    case noDocument
    /// The source, its revision or the installed document changed after planning, for
    /// example a reload from disk while the sheet was open.
    case staleSource
    /// The App's writer activation refused the change.
    case writerPreflightFailed
    /// The native insert ran but the App kept the pre-write source.
    case writeNotApplied
}

public enum EditorLineBreakConversionOutcome: Equatable, Sendable {
    case converted(LineBreakConversion)
    case nothingToConvert(LineBreakConversion)
    case cancelled
    case refused(EditorLineBreakConversionRefusal)
    /// The insert ran but its result no longer matches the plan (reconciled or unobservable).
    case unverifiedWrite
}

/// A conversion planned on one exact installed source, waiting for the sheet's answer.
struct EditorLineBreakConversionPlan {
    let conversion: LineBreakConversion
    let scope: LineBreakConversionScope
    let source: String
    let revision: Int
    let installation: EditorDocumentBindingInstallation?
    let priorSelection: NSRange
}

@MainActor
public extension EditorCommandDispatcher {
    /// Format ▸ Line Breaks: converts the focused editor's selection, or its whole document
    /// when nothing is selected, after the confirmation sheet. Only the editor on the key
    /// window's responder chain takes it, as for Replace: nothing happens when focus is in
    /// the sidebar, the preview or the find bar, and a nil-targeted action can no longer
    /// fall back to the window behind Settings or a sheet. Returns whether it was delivered.
    @discardableResult
    static func performLineBreakConversion(_ operation: LineBreakConversionOperation) -> Bool {
        guard let window = EditorReplaceCommandDispatcher.keyWindow,
              let editor = EditorReplaceCommandDispatcher.responderChainEditor(in: window)
        else { return false }
        return NSApplication.shared.sendAction(lineBreakConversionSelector(for: operation), to: editor, from: nil)
    }
}

@MainActor
extension EditorCommandDispatcher {
    static func lineBreakConversionSelector(for operation: LineBreakConversionOperation) -> Selector {
        switch operation {
        case .softToHard:
            #selector(STTextView.plainsongConvertSoftLineBreaksToHard(_:))
        case .hardToSoft:
            #selector(STTextView.plainsongConvertHardLineBreaksToSoft(_:))
        case .softToParagraphs:
            #selector(STTextView.plainsongConvertSoftLineBreaksToParagraphs(_:))
        }
    }
}

@MainActor
extension STTextView {
    @objc func plainsongConvertSoftLineBreaksToHard(_: Any?) {
        plainsongConvertLineBreaks(.softToHard)
    }

    @objc func plainsongConvertHardLineBreaksToSoft(_: Any?) {
        plainsongConvertLineBreaks(.hardToSoft)
    }

    @objc func plainsongConvertSoftLineBreaksToParagraphs(_: Any?) {
        plainsongConvertLineBreaks(.softToParagraphs)
    }

    private func plainsongConvertLineBreaks(_ operation: LineBreakConversionOperation) {
        // As for the other Format commands: AppKit can fall back to the main window while
        // Settings or a sheet is key, and a text view that is not key must not convert.
        if let window, !window.isKeyWindow, NSApp?.keyWindow != nil {
            return
        }
        (textDelegate as? MarkdownTextViewCoordinator)?.performLineBreakConversion(operation, in: self)
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    /// Plans, confirms and applies one conversion, then returns keyboard focus to the
    /// editor. A refusal beeps; Cancel and an empty plan leave everything as it was.
    func performLineBreakConversion(
        _ operation: LineBreakConversionOperation,
        in textView: STTextView,
        completion: (@MainActor (EditorLineBreakConversionOutcome) -> Void)? = nil
    ) {
        let plan: EditorLineBreakConversionPlan
        switch planLineBreakConversion(operation, in: textView) {
        case let .failure(refusal):
            NSSound.beep()
            completion?(.refused(refusal))
            return
        case let .success(value):
            plan = value
        }
        let summary = EditorLineBreakConversionSummary(
            conversion: plan.conversion,
            scope: plan.scope,
            source: plan.source
        )
        isLineBreakConversionSheetOpen = true
        lineBreakConversionPresenter.present(summary, in: textView.window) { [weak self, weak textView] confirmed in
            guard let self else { return }
            isLineBreakConversionSheetOpen = false
            guard let textView else { return }
            let outcome: EditorLineBreakConversionOutcome = if !summary.confirmsConversion {
                .nothingToConvert(plan.conversion)
            } else if confirmed {
                applyLineBreakConversion(plan, in: textView)
            } else {
                .cancelled
            }
            if case .refused = outcome {
                NSSound.beep()
            }
            // The sheet leaves the editor first responder, but say so explicitly: this is
            // a Format command and typing continues in the editor afterwards.
            if let window = textView.window, window.firstResponder !== textView {
                window.makeFirstResponder(textView)
            }
            completion?(outcome)
        }
    }

    /// Plans on the exact installed source the sheet will describe.
    func planLineBreakConversion(
        _ operation: LineBreakConversionOperation,
        in textView: STTextView
    ) -> Result<EditorLineBreakConversionPlan, EditorLineBreakConversionRefusal> {
        guard !textView.hasMarkedText() else { return .failure(.markedText) }
        guard textView.isEditable, !editingBehaviorGuard.isApplying, !hasPendingWriterLease,
              !isLineBreakConversionSheetOpen, textView.window?.attachedSheet == nil
        else {
            return .failure(.busy)
        }
        guard isPreparedDocumentInstalled, let snapshot = currentInstalledSourceSnapshot else {
            return .failure(.noDocument)
        }
        let source = snapshot.source
        guard MarkdownTextView.plainTextMatches(textView, source) else { return .failure(.staleSource) }
        let selection = textView.selectedRange().clamped(toLength: source.utf16.count)
        let scope: LineBreakConversionScope = selection.length > 0 ? .selection(selection) : .document
        let conversion = LineBreakConverter.convert(
            operation,
            in: source,
            scope: scope,
            fileKind: commandProxy?.currentFileKind() ?? .markdown
        )
        return .success(EditorLineBreakConversionPlan(
            conversion: conversion,
            scope: scope,
            source: source,
            revision: snapshot.revision,
            installation: currentDocumentBindingInstallation,
            priorSelection: selection
        ))
    }

    /// Writes a confirmed plan as one editor change and one Undo step, through the writer
    /// activation every editor mutation takes (`performPreflightedTextMutation`). The
    /// conversion's combined edit is one replacement from its first edit to its last, so it
    /// shares Replace All's single authorized insert, selection undo and WYSIWYG handling.
    func applyLineBreakConversion(
        _ plan: EditorLineBreakConversionPlan,
        in textView: STTextView
    ) -> EditorLineBreakConversionOutcome {
        guard !textView.hasMarkedText() else { return .refused(.markedText) }
        guard textView.isEditable, !editingBehaviorGuard.isApplying, !hasPendingWriterLease else {
            return .refused(.busy)
        }
        guard isLineBreakConversionPlanCurrent(plan, in: textView) else { return .refused(.staleSource) }
        guard let edit = plan.conversion.combinedEdit(in: plan.source) else {
            return .nothingToConvert(plan.conversion)
        }
        let expected = (plan.source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        let postSelection = plan.conversion.convertedRange(for: plan.priorSelection)
        var preWriteRevision: Int?
        var becameStale = false
        var suspendedPresentation = false
        var converted = false
        let previousResetRevision = minimumReconciledHighlightRevision
        defer {
            if suspendedPresentation, !converted {
                restoreFailedBatchPresentation(in: textView, previousResetRevision: previousResetRevision)
            }
        }
        let opened = performPreflightedTextMutation(in: textView) {
            // Writer activation can synchronize the view; only the planned base may change.
            guard isLineBreakConversionPlanCurrent(plan, in: textView),
                  let revision = currentInstalledSourceSnapshot?.revision
            else {
                becameStale = true
                return
            }
            preWriteRevision = revision
            suspendedPresentation = suspendBatchReplacePresentation(in: textView)
            insertAuthorizedBatch(
                .plain(edit.replacement),
                enclosing: edit.range,
                postSelection: postSelection,
                preWrite: EditorDocumentSourceSnapshot(source: plan.source, revision: revision),
                in: textView
            )
        }
        guard !becameStale else { return .refused(.staleSource) }
        guard opened, let preWriteRevision else { return .refused(.writerPreflightFailed) }
        let outcome = observedLineBreakConversionOutcome(plan, expected: expected, preWriteRevision: preWriteRevision)
        converted = outcome == .converted(plan.conversion)
        return outcome
    }

    /// What the authoritative post-write snapshot shows, not the fact that the insert ran:
    /// the App can refuse (restore) or reconcile a publication.
    private func observedLineBreakConversionOutcome(
        _ plan: EditorLineBreakConversionPlan,
        expected: String,
        preWriteRevision: Int
    ) -> EditorLineBreakConversionOutcome {
        guard let observed = currentInstalledSourceSnapshot else { return .unverifiedWrite }
        if observed.revision > preWriteRevision, ExactSourceText.matches(observed.source, expected) {
            return .converted(plan.conversion)
        }
        if observed.revision == preWriteRevision, ExactSourceText.matches(observed.source, plan.source) {
            return .refused(.writeNotApplied)
        }
        return .unverifiedWrite
    }

    private func isLineBreakConversionPlanCurrent(
        _ plan: EditorLineBreakConversionPlan,
        in textView: STTextView
    ) -> Bool {
        guard isPreparedDocumentInstalled, let snapshot = currentInstalledSourceSnapshot,
              snapshot.revision == plan.revision,
              currentDocumentBindingInstallation == plan.installation
        else { return false }
        return ExactSourceText.matches(snapshot.source, plan.source)
            && MarkdownTextView.plainTextMatches(textView, plan.source)
    }
}
