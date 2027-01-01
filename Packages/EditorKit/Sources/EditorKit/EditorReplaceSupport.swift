import AppKit
import MarkdownCore
import STTextView

/// Retains the model of the last applied attribute pass for WYSIWYG Replace proof.
@MainActor
struct EditorReplacePresentationSnapshot {
    let styledText: HighlightedText, installation: EditorDocumentBindingInstallation?, sourceRevision: Int?
    init(styledText: HighlightedText, coordinator: MarkdownTextViewCoordinator?) {
        self.styledText = styledText
        installation = coordinator?.currentDocumentBindingInstallation
        sourceRevision = coordinator?.currentInstalledSourceSnapshot?.revision
    }
}

// MARK: - WYSIWYG Replace Proof & Batch Presentation Suspension

@MainActor
extension MarkdownTextViewCoordinator {
    func isReplaceRangeRevealed(_ match: NSRange, in textView: STTextView) -> Bool {
        guard let view = textView as? MarkdownSTTextView, view.wysiwygZeroWidthContentStorageDelegate != nil
        else { return true }
        guard let inst = view.replacePresentationSnapshot, inst.installation == currentDocumentBindingInstallation,
              inst.sourceRevision == currentInstalledSourceSnapshot?.revision,
              let plan = inst.styledText.foldPlan, let storage = MarkdownTextView.textStorage(of: view),
              inst.styledText.range.containsRange(match, requireNonEmpty: true),
              NSRange(0, storage.length).containsRange(inst.styledText.range, requireNonEmpty: true),
              ExactSourceText.matches(
                  (storage.string as NSString).substring(with: inst.styledText.range), inst.styledText.sourceString
              )
        else { return false }
        var foldProof = [match], imageProof = [match]
        for reg in plan.regions where reg.sourceRange.intersects(match)
            && WYSIWYGInlineFoldPresentation.includes(reg.kind, linkFoldingEnabled: plan.linkFoldingEnabled)
        {
            guard reg.isRevealed, inst.styledText.range.containsRange(reg.sourceRange, requireNonEmpty: true)
            else { return false }
            for sub in reg.foldRanges where sub.length > 0 {
                guard reg.sourceRange.containsRange(sub, requireNonEmpty: true) else { return false }
                foldProof.append(sub)
            }
        }
        for img in plan.imageRegions where img.sourceRange.intersects(match) {
            guard inst.styledText.range.containsRange(img.sourceRange, requireNonEmpty: true) else { return false }
            imageProof.append(img.sourceRange)
        }
        let has: ([NSRange], ([NSAttributedString.Key: Any]) -> Bool) -> Bool = { ranges, pred in
            ranges.contains { range in
                var found = false
                storage.enumerateAttributes(in: range) { attrs, _, stop in
                    if pred(attrs) {
                        found = true
                        stop.pointee = true
                    }
                }
                return found
            }
        }
        return !has(foldProof, WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes)
            && !has(imageProof) { $0[WYSIWYGImagePresentationMarker.attribute] != nil }
            && !has([match]) { $0[WYSIWYGTableRowPresentationMarker.attribute] != nil }
    }

    /// Only the navigation action can remove projection. An already selected but re-folded
    /// match refuses with zero effect; it never silently reveals and commits in one action.
    func revealReplaceImageAfterNavigation(_ match: NSRange, in textView: STTextView) {
        guard textView.selectedRange() == match, let view = textView as? MarkdownSTTextView,
              let storage = MarkdownTextView.textStorage(of: view),
              NSRange(0, storage.length).containsRange(match, requireNonEmpty: true) else { return }
        var locs: Set<Int> = []
        storage.enumerateAttribute(WYSIWYGImagePresentationMarker.attribute, in: match) { val, _, _ in
            if let mk = val as? WYSIWYGImagePresentationMarker { locs.insert(mk.sourceRange.location) }
        }
        locs.forEach { view.revealWYSIWYGImagePresentationIfNeeded(at: $0) }
    }

    /// Suspends WYSIWYG projection attributes over the paragraph-expanded enclosing batch slice.
    func suspendBatchReplacePresentation(in textView: STTextView, enclosing: NSRange? = nil) -> Bool {
        guard let view = textView as? MarkdownSTTextView, view.wysiwygZeroWidthContentStorageDelegate != nil,
              let storage = MarkdownTextView.textStorage(of: view) else { return false }
        let mgr = view.undoManager, restoreUndo = mgr?.isUndoRegistrationEnabled == true
        if restoreUndo { mgr?.disableUndoRegistration() }
        let target = enclosing.map {
            (storage.string as NSString).paragraphRange(for: $0.clamped(toLength: storage.length))
        }
            ?? NSRange(0, storage.length)
        let keys = [
            WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute,
            WYSIWYGImagePresentationMarker.attribute, WYSIWYGTableRowPresentationMarker.attribute,
        ]
        storage.beginEditing()
        keys.forEach { storage.removeAttribute($0, range: target) }
        storage.endEditing()
        if restoreUndo { mgr?.enableUndoRegistration() }
        view.replacePresentationSnapshot = nil
        imageThumbnailPresentationController.documentTextDidChange(in: view)
        if let tr = NSTextRange(target, in: view.textContentManager) {
            view.textLayoutManager.invalidateLayout(for: tr)
        }
        view.needsDisplay = true
        return true
    }

    func restoreFailedBatchPresentation(in textView: STTextView, previousResetRevision: Int?) {
        // #144 may already have reset/restarted through applyReconciledSource.
        guard minimumReconciledHighlightRevision == previousResetRevision,
              let view = textView as? MarkdownSTTextView else { return }
        lastAppliedHighlightFoldPlan = nil
        view.replacePresentationSnapshot = nil
        imageThumbnailPresentationController.documentTextDidChange(in: view)
        minimumReconciledHighlightRevision = invalidateReconciledPresentation?() ?? scheduleDirectHighlight(in: view)
    }
}

// MARK: - Cycle-Free Selection Undo & Rejected-Write Undo Guard

/// Native text undo owns source restoration. This action restores selection only
/// after the same native Undo/Redo group has finished, so STTextView's own range
/// restoration cannot overwrite it. Registration waits until the insert returns;
/// rejected writes therefore create neither a selection action nor an undo step.
@MainActor
final class EditorReplaceBatchSelectionUndo {
    private weak var textView: STTextView?
    init(textView: STTextView) {
        self.textView = textView
    }

    func register(priorSelection: NSRange, postSelection: NSRange) {
        // Use the same target as the native edit so clearing the view's history also removes
        // its selection actions. The handler retains this helper.
        guard let textView else { return }
        textView.undoManager?.registerUndo(withTarget: textView) { [self] _ in
            MainActor.assumeIsolated { self.restoreAfterNativeGroup(priorSelection, inverse: postSelection) }
        }
    }

    private func restoreAfterNativeGroup(_ selection: NSRange, inverse: NSRange) {
        guard let view = textView, let mgr = view.undoManager else { return }
        let name: Notification.Name = mgr.isUndoing ? .NSUndoManagerDidUndoChange : .NSUndoManagerDidRedoChange
        let token = NotificationToken(), center = NotificationCenter.default
        token.set(center.addObserver(forName: name, object: mgr, queue: nil) { [weak view, token] _ in
            token.cancel()
            MainActor.assumeIsolated {
                guard let view else { return }
                let len = MarkdownTextView.textStorage(of: view)?.length ?? 0
                view.textSelection = selection.clamped(toLength: len)
            }
        })
        mgr.registerUndo(withTarget: view) { [self] _ in
            MainActor.assumeIsolated { self.restoreAfterNativeGroup(inverse, inverse: selection) }
        }
    }
}

/// Keeps a Replace whose write was not applied from leaving an undo step.
///
/// STTextView registers the undo group for a native insert **after** it has notified the
/// delegate, and the coordinator settles a rejected publication inside that notification by
/// restoring the authoritative source. Without this guard the insert's group is still
/// registered afterwards, so `.refused(.writeNotApplied)` would leave a no-op step that
/// swallows the user's next Undo. The guard observes the executor's own write only: when the
/// text-did-change notification shows the exact pre-write source at the pre-write revision in
/// both the App snapshot and the native view, it disables undo registration until the insert
/// returns. The coordinator can then retain prior history for that exact rollback.
/// A reconciliation to different source still invalidates the native ranges.
@MainActor
final class EditorReplaceRejectedWriteUndo {
    private weak var textView: STTextView?, coordinator: MarkdownTextViewCoordinator?
    private let base: EditorDocumentSourceSnapshot, onAppliedChange: () -> Void
    private var observer: NotificationToken?
    private(set) var didSuppressUndoRegistration = false

    init(
        textView: STTextView, coordinator: MarkdownTextViewCoordinator,
        preWriteSource: String, preWriteRevision: Int, onAppliedChange: @escaping () -> Void = {}
    ) {
        self.textView = textView
        self.coordinator = coordinator
        self.onAppliedChange = onAppliedChange
        base = EditorDocumentSourceSnapshot(source: preWriteSource, revision: preWriteRevision)
    }

    /// Runs `write` with the guard armed and always restores undo registration afterwards.
    func guarding(_ write: () -> Void) {
        // The coordinator retains earlier history when App restores exactly this base.
        let previousBase = coordinator?.guardedReplacementBase
        coordinator?.guardedReplacementBase = base
        defer { coordinator?.guardedReplacementBase = previousBase }
        observer = NotificationToken(NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification, object: textView, queue: nil
        ) { [weak self] _ in MainActor.assumeIsolated { self?.textDidChange() } })
        defer {
            observer = nil
            if didSuppressUndoRegistration { textView?.undoManager?.enableUndoRegistration() }
        }
        write()
    }

    private func textDidChange() {
        defer {
            if !didSuppressUndoRegistration, let snap = coordinator?.currentInstalledSourceSnapshot,
               snap.revision > base.revision { onAppliedChange() }
        }
        guard !didSuppressUndoRegistration, let textView, let coordinator, let mgr = textView.undoManager,
              mgr.isUndoRegistrationEnabled, let snap = coordinator.currentInstalledSourceSnapshot,
              snap == base else { return }
        let matches = MarkdownTextView.textStorage(of: textView) != nil
            ? MarkdownTextView.plainTextMatches(textView, base.source)
            : ExactSourceText.matches(textView.text ?? "", base.source)
        if matches {
            mgr.disableUndoRegistration()
            didSuppressUndoRegistration = true
        }
    }
}

// MARK: - Replace Batch Spike Compatibility (`AppTests/EditorReplaceBatchSpikeAppTests`)

/// R0-only Replace All mechanism candidates (`docs/editor-replace-gates.md` §3.3).
///
/// Not a user-facing Replace API. App UI must not call this. `ranges` must be
/// left-to-right, non-overlapping, and inside the live source; otherwise the
/// spike refuses before writer activation or undo grouping.
enum EditorReplaceBatchMechanism: String { case reverseOrderedNativeEdits, minimalEnclosingRange, fullDocument }

struct EditorReplaceBatchRequest {
    let ranges: [NSRange], replacement: String, isAuthorized: Bool, postSelection: NSRange?
    init(ranges: [NSRange], replacement: String, isAuthorized: Bool = true, postSelection: NSRange? = nil) {
        self.ranges = ranges
        self.replacement = replacement
        self.isAuthorized = isAuthorized
        self.postSelection = postSelection
    }
}

struct EditorReplaceBatchResult: Equatable {
    let applied: Bool, mechanism: EditorReplaceBatchMechanism, nativeEditCount: Int
}

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func performReplaceBatchSpike(
        _ req: EditorReplaceBatchRequest, using mech: EditorReplaceBatchMechanism, in textView: STTextView
    ) -> EditorReplaceBatchResult {
        let src = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let construct = EditorReplaceSourceConstruction.self
        guard req.isAuthorized, !req.ranges.isEmpty, let enc = construct.enclosingRange(of: req.ranges),
              let slice = construct.replacedSlice(src, enclosing: enc, ranges: req.ranges, replacement: req.replacement)
        else { return .init(applied: false, mechanism: mech, nativeEditCount: 0) }
        let full: String? = mech == .fullDocument
            ? construct.replacedSource(src, ranges: req.ranges, replacement: req.replacement) : nil
        if mech == .fullDocument, full == nil { return .init(applied: false, mechanism: mech, nativeEditCount: 0) }
        var count = 0
        let applied = performPreflightedTextMutation(in: textView) {
            textView.breakUndoCoalescing()
            let mgr = textView.undoManager, prior = textView.selectedRange()
            mgr?.beginUndoGrouping()
            defer { mgr?.endUndoGrouping() }
            mgr?.registerUndo(withTarget: textView) { view in MainActor.assumeIsolated { view.textSelection = prior } }
            editingBehaviorGuard.isApplying = true
            switch mech {
            case .reverseOrderedNativeEdits:
                for range in req.ranges.reversed() {
                    textView.insertText(
                        req.replacement,
                        replacementRange: range
                    )
                    count += 1
                }
            case .minimalEnclosingRange:
                textView.insertText(slice, replacementRange: enc)
                count += 1
            case .fullDocument:
                textView.insertText(full ?? "", replacementRange: NSRange(0, (src as NSString).length))
                count += 1
            }
            editingBehaviorGuard.isApplying = false
            if let post = req.postSelection {
                textView.textSelection = post
                EditorReplaceBatchSelectionUndo(textView: textView).register(priorSelection: prior, postSelection: post)
            }
        }
        return .init(applied: applied && count > 0, mechanism: mech, nativeEditCount: count)
    }
}
