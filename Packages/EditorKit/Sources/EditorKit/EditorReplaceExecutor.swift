import AppKit
import MarkdownCore
import STTextView

@MainActor
extension MarkdownTextViewCoordinator {
    private enum CommittedWriteResult {
        case matched(EditorDocumentSourceSnapshot), writerPreflightFailed, writeNotApplied, unverifiedWrite
    }

    // MARK: - Single Replace

    func performSingleReplace(
        _ request: EditorReplaceRequest, authorization: EditorReplaceAuthorization,
        controller: EditorFindController, in textView: STTextView
    ) -> EditorReplaceOutcome {
        if textView.hasMarkedText() { return .refused(.markedText) }
        let source: String
        switch validateBaseReplace(request, controller: controller, in: textView) {
        case let .failure(err): return .refused(err)
        case let .success(val): source = val
        }
        guard let match = request.session.currentMatch else { return .refused(.noCurrentMatch) }
        guard authorization.allowsCommit() else { return .refused(.unauthorized) }
        guard isPreparedDocumentInstalled, textView.selectedRange() == match.range else {
            controller.activateCurrentMatch()
            observeNavigationCommand(controller.pendingNavigationCommand)
            _ = applyPendingNavigationIfPossible(in: textView)
            revealReplaceImageAfterNavigation(match.range, in: textView)
            return .navigatedToCurrentMatch(match.range)
        }
        guard isReplaceRangeRevealed(match.range, in: textView) else { return .refused(.wysiwygRangeNotRevealed) }
        switch EditorReplacePlanner.planOneMatch(
            session: request.session, source: source, replacement: request.replacement
        ) {
        case let .failure(refusal): return .refused(.invalidPlan(refusal))
        case let .success(plan) where plan.isLiteralIdentical:
            let cont = EditorReplaceContinuationPlanning.afterLiteralIdentical(plan: plan, session: request.session)
            controller.installContinuation(cont)
            observeNavigationCommand(controller.pendingNavigationCommand)
            _ = applyPendingNavigationIfPossible(in: textView)
            return .advancedIdentical(cont)
        case let .success(plan):
            return commitSingleSourceChange(plan, preWriteSource: source, controller: controller, in: textView)
        }
    }

    private func commitSingleSourceChange(
        _ plan: EditorReplaceOneMatchPlan, preWriteSource: String,
        controller: EditorFindController, in textView: STTextView
    ) -> EditorReplaceOutcome {
        guard plan.match.range.fits(inUTF16Length: (preWriteSource as NSString).length) else {
            return .refused(.invalidPlan(.noCurrentMatch))
        }
        let result = commitAuthorizedWrite(
            preWriteSource: preWriteSource, controller: controller, in: textView
        ) { rev in
            insertAuthorizedReplacement(
                plan.replacement, range: plan.match.range,
                preWriteSource: preWriteSource, preWriteRevision: rev, in: textView
            )
        } verify: {
            Self.matchesSingleReplacement(
                observed: $0, preWrite: preWriteSource, range: plan.match.range, replacement: plan.replacement
            )
        }
        switch result {
        case let .matched(obs):
            let ok = controller.admitReplacementPublication(
                plan: plan, text: obs.source, revision: UInt64(obs.revision)
            )
            return ok ? .replaced(plan) : .unverifiedWrite
        case .writerPreflightFailed: return .refused(.writerPreflightFailed)
        case .writeNotApplied: return .refused(.writeNotApplied)
        case .unverifiedWrite: return .unverifiedWrite
        }
    }

    /// Single Replace and preview clicks share one native undo step per authorized edit.
    func insertAuthorizedReplacement(
        _ replacement: String, range: NSRange, preWriteSource: String, preWriteRevision: Int, in textView: STTextView
    ) {
        textView.breakUndoCoalescing()
        editingBehaviorGuard.isApplying = true
        defer {
            editingBehaviorGuard.isApplying = false
            textView.breakUndoCoalescing()
        }
        // A write whose publication is rejected leaves no undo step (Decision Log).
        EditorReplaceRejectedWriteUndo(
            textView: textView, coordinator: self, preWriteSource: preWriteSource, preWriteRevision: preWriteRevision
        ).guarding { textView.insertText(replacement, replacementRange: range) }
    }

    /// Verifies `observed == preWrite[0..<loc] + replacement + preWrite[maxRange...]` in exact UTF-16.
    private static func matchesSingleReplacement(
        observed: String, preWrite: String, range: NSRange, replacement: String
    ) -> Bool {
        let obsNS = observed as NSString, preNS = preWrite as NSString, repLen = (replacement as NSString).length
        guard obsNS.length == preNS.length - range.length + repLen else { return false }
        if repLen > 0,
           obsNS.compare(replacement, options: .literal, range: NSRange(range.location, repLen)) != .orderedSame
        {
            return false
        }
        let pre = NSRange(0, range.location), sufStart = NSMaxRange(range), sufLen = preNS.length - sufStart
        if pre.length > 0, !ExactSourceText.matches(obsNS.substring(with: pre), preNS.substring(with: pre)) {
            return false
        }
        if sufLen > 0, !ExactSourceText.matches(
            obsNS.substring(with: NSRange(range.location + repLen, sufLen)),
            preNS.substring(with: NSRange(sufStart, sufLen))
        ) { return false }
        return true
    }

    // MARK: - Batch Replace

    func performBatchReplace(_ command: EditorReplaceBatchCommand,
                             in textView: STTextView) -> EditorReplaceBatchOutcome
    {
        let prepared = command.prepared, source: String
        switch preflightBatchChecks(command, in: textView) {
        case let .failure(refusal): return .refused(refusal)
        case let .success(val): source = val
        }
        guard prepared.plan.changedCount > 0 else { return .noChanges(prepared.plan) }
        guard let enclosing = prepared.plan.enclosingRange, let slice = prepared.replacementSlice else {
            return .refused(.invalidPlan(.noCurrentMatch))
        }
        let preCaret = textView.selectedRange().location, prevResetRev = minimumReconciledHighlightRevision
        var suspended = false, replaced = false
        defer {
            if suspended, !replaced {
                restoreFailedBatchPresentation(in: textView, previousResetRevision: prevResetRev)
            }
        }
        let res = commitAuthorizedWrite(
            preWriteSource: source, controller: command.controller, in: textView
        ) { rev in
            suspended = suspendBatchReplacePresentation(in: textView, enclosing: enclosing)
            insertAuthorizedBatch(
                .plain(slice), enclosing: enclosing, postSelection: prepared.postSelection,
                preWrite: .init(source: source, revision: rev), in: textView
            )
        } verify: { ExactSourceText.matches($0, prepared.expectedSource) }
        switch res {
        case let .matched(obs):
            let admitted = command.controller.admitBatchReplacementPublication(.init(
                plan: prepared.plan, text: obs.source, revision: UInt64(obs.revision),
                preWriteCurrentMatch: command.request.session.currentMatch,
                preWriteCaretUTF16: preCaret, mappedAnchorUTF16: prepared.postSelection.location
            ))
            replaced = admitted
            return admitted ? .replaced(prepared.plan) : .unverifiedWrite
        case .writerPreflightFailed: return .refused(.writerPreflightFailed)
        case .writeNotApplied: return .refused(.writeNotApplied)
        case .unverifiedWrite: return .unverifiedWrite
        }
    }

    private func preflightBatchChecks(
        _ cmd: EditorReplaceBatchCommand, in textView: STTextView
    ) -> Result<String, EditorReplaceBatchRefusal> {
        guard !textView.hasMarkedText() else { return .failure(.markedText) }
        let source: String
        switch validateBaseReplace(cmd.request, controller: cmd.controller, in: textView) {
        case .failure(.staleIdentity): return .failure(.staleIdentity)
        case .failure(.staleRevision): return .failure(.staleRevision)
        case .failure(.staleQueryGeneration): return .failure(.staleQueryGeneration)
        case .failure: return .failure(.staleSession)
        case let .success(val): source = val
        }
        if let err = validateBatchPlan(cmd, source: source) ?? cmd.recheck() { return .failure(err) }
        guard !textView.hasMarkedText() else { return .failure(.markedText) }
        guard cmd.authorization.allowsCommit() else { return .failure(.unauthorized) }
        if let err = cmd.recheck() { return .failure(err) }
        return textView.hasMarkedText() ? .failure(.markedText) : .success(source)
    }

    private func validateBatchPlan(_ cmd: EditorReplaceBatchCommand, source: String) -> EditorReplaceBatchRefusal? {
        guard !cmd.request.session.isTruncated else { return .invalidPlan(.truncatedSession) }
        let plan = cmd.prepared.plan
        guard plan.query == cmd.request.session.query,
              ExactSourceText.matches(plan.replacement, cmd.request.replacement),
              plan.allRanges == cmd.request.session.matches.map(\.range),
              plan.totalCount == cmd.request.session.total else { return .staleSession }
        return ExactSourceText.matches(source, cmd.prepared.sourceSnapshot) ? nil : .staleRevision
    }

    enum BatchSlice { case plain(String), attributed(NSAttributedString) }

    /// The one native insert of a prepared enclosing slice, inside the writer-authorized closure.
    /// Line-break conversion, Cut and Edit ▸ Delete of several ranges write through it as well.
    /// The plain slice gets typing attributes when inserted; the attributed slice keeps its own.
    func insertAuthorizedBatch(
        _ slice: BatchSlice, priorSelection: NSRange? = nil, enclosing: NSRange, postSelection: NSRange,
        preWrite: EditorDocumentSourceSnapshot, in textView: STTextView
    ) {
        textView.breakUndoCoalescing()
        let mgr = textView.undoManager, prior = priorSelection ?? textView.selectedRange()
        var openedGroup = false, appliedChange = false
        editingBehaviorGuard.isApplying = true
        let rejected = EditorReplaceRejectedWriteUndo(
            textView: textView, coordinator: self, preWriteSource: preWrite.source,
            preWriteRevision: preWrite.revision
        ) {
            guard !openedGroup else { return }
            appliedChange = true
            mgr?.beginUndoGrouping()
            openedGroup = mgr != nil
        }
        rejected.guarding {
            switch slice {
            case let .plain(text): textView.insertText(text, replacementRange: enclosing)
            case let .attributed(text): textView.insertText(text, replacementRange: enclosing)
            }
        }
        editingBehaviorGuard.isApplying = false
        if !appliedChange || rejected.didSuppressUndoRegistration {
            textView.textSelection = prior
        } else {
            textView.textSelection = postSelection
            let undo = EditorReplaceBatchSelectionUndo(textView: textView)
            undo.register(priorSelection: prior, postSelection: postSelection)
        }
        if openedGroup { mgr?.endUndoGrouping() }
        textView.breakUndoCoalescing()
    }

    private func validateBaseReplace(
        _ req: EditorReplaceRequest, controller: EditorFindController, in textView: STTextView
    ) -> Result<String, EditorReplaceRefusal> {
        guard req.documentIdentity == controller.documentBinding.identity,
              req.documentIdentity == currentDocumentIdentity else { return .failure(.staleIdentity) }
        guard let snap = currentInstalledSourceSnapshot, req.sourceRevision == controller.documentBinding.revision,
              req.sourceRevision == UInt64(snap.revision) else { return .failure(.staleRevision) }
        guard req.queryGeneration == controller.queryGeneration else { return .failure(.staleQueryGeneration) }
        guard controller.session == req.session else { return .failure(.staleSession) }
        let matchesNative = MarkdownTextView.textStorage(of: textView) != nil
            ? MarkdownTextView.plainTextMatches(textView, snap.source)
            : ExactSourceText.matches(textView.text ?? "", snap.source)
        guard matchesNative, ExactSourceText.matches(snap.source, controller.documentBinding.text)
        else { return .failure(.staleRevision) }
        return .success(snap.source)
    }

    private func commitAuthorizedWrite(
        preWriteSource: String, controller: EditorFindController, in textView: STTextView,
        write: (Int) -> Void, verify: (String) -> Bool
    ) -> CommittedWriteResult {
        var preRev: Int?
        let opened = performPreflightedTextMutation(in: textView) {
            guard let rev = currentInstalledSourceSnapshot?.revision else { return }
            preRev = rev
            controller.armedReplacementPublication = .init()
            write(rev)
        }
        guard opened, let preRev else {
            controller.abandonReplacementPublication()
            return .writerPreflightFailed
        }
        guard let obs = currentInstalledSourceSnapshot else {
            controller.abandonReplacementPublication()
            return .unverifiedWrite
        }
        if obs.revision > preRev, verify(obs.source) { return .matched(obs) }
        controller.abandonReplacementPublication()
        if obs.revision == preRev, ExactSourceText.matches(obs.source, preWriteSource) { return .writeNotApplied }
        controller.documentTextDidChange(text: obs.source, revision: UInt64(max(0, obs.revision)))
        return .unverifiedWrite
    }
}
