import AppKit
import MarkdownCore
import STTextView

// MARK: - Single Replace Executor

@MainActor
extension MarkdownTextViewCoordinator {
    func performSingleReplace(
        _ request: EditorReplaceRequest,
        authorization: EditorReplaceAuthorization,
        controller: EditorFindController,
        in textView: STTextView
    ) -> EditorReplaceOutcome {
        if textView.hasMarkedText() { return .refused(.markedText) }
        let eligible: (match: TextSearchMatch, source: String)
        switch validatedReplace(request, controller: controller, in: textView) {
        case let .failure(refusal): return .refused(refusal)
        case let .success(value): eligible = value
        }
        guard authorization.allowsCommit() else { return .refused(.unauthorized) }
        guard isPreparedDocumentInstalled, textView.selectedRange() == eligible.match.range else {
            controller.activateCurrentMatch()
            observeNavigationCommand(controller.pendingNavigationCommand)
            _ = applyPendingNavigationIfPossible(in: textView)
            revealReplaceImageAfterNavigation(eligible.match.range, in: textView)
            return .navigatedToCurrentMatch(eligible.match.range)
        }
        guard isReplaceRangeRevealed(eligible.match.range, in: textView) else {
            return .refused(.wysiwygRangeNotRevealed)
        }
        switch EditorReplacePlanner.planOneMatch(
            session: request.session, source: eligible.source, replacement: request.replacement
        ) {
        case let .failure(refusal):
            return .refused(.invalidPlan(refusal))
        case let .success(plan) where plan.isLiteralIdentical:
            let continuation = EditorReplaceContinuationPlanning.afterLiteralIdentical(
                plan: plan, session: request.session
            )
            controller.installUnchangedContinuation(continuation)
            observeNavigationCommand(controller.pendingNavigationCommand)
            _ = applyPendingNavigationIfPossible(in: textView)
            return .advancedIdentical(continuation)
        case let .success(plan):
            return commitSingleSourceChange(plan, preWriteSource: eligible.source, controller: controller, in: textView)
        }
    }

    private func validatedReplace(
        _ request: EditorReplaceRequest, controller: EditorFindController, in textView: STTextView
    ) -> Result<(match: TextSearchMatch, source: String), EditorReplaceRefusal> {
        guard request.documentIdentity == controller.documentBinding.identity,
              request.documentIdentity == currentDocumentIdentity
        else { return .failure(.staleIdentity) }
        guard let snapshot = currentInstalledSourceSnapshot,
              request.sourceRevision == controller.documentBinding.revision,
              request.sourceRevision == UInt64(snapshot.revision)
        else { return .failure(.staleRevision) }
        guard request.queryGeneration == controller.queryGeneration else { return .failure(.staleQueryGeneration) }
        guard controller.session == request.session else { return .failure(.staleSession) }
        guard let match = request.session.currentMatch else { return .failure(.noCurrentMatch) }
        guard nativeBufferMatches(snapshot.source, in: textView),
              ExactSourceText.matches(snapshot.source, controller.documentBinding.text)
        else { return .failure(.staleRevision) }
        return .success((match, snapshot.source))
    }

    private func commitSingleSourceChange(
        _ plan: EditorReplaceOneMatchPlan,
        preWriteSource: String,
        controller: EditorFindController,
        in textView: STTextView
    ) -> EditorReplaceOutcome {
        let preLength = (preWriteSource as NSString).length
        guard plan.match.range.fits(inUTF16Length: preLength) else { return .refused(.invalidPlan(.noCurrentMatch)) }
        var preWriteRevision: Int?
        let opened = performPreflightedTextMutation(in: textView) {
            guard let revision = currentInstalledSourceSnapshot?.revision else { return }
            preWriteRevision = revision
            controller.armReplacementPublication()
            textView.breakUndoCoalescing()
            editingBehaviorGuard.isApplying = true
            defer { editingBehaviorGuard.isApplying = false }
            EditorReplaceRejectedWriteUndo(
                textView: textView, coordinator: self,
                preWriteSource: preWriteSource, preWriteRevision: revision
            ).guarding {
                textView.insertText(plan.replacement, replacementRange: plan.match.range)
            }
            textView.breakUndoCoalescing()
        }
        guard opened, let preWriteRevision else {
            controller.abandonReplacementPublication()
            return .refused(.writerPreflightFailed)
        }
        guard let observed = currentInstalledSourceSnapshot else {
            controller.abandonReplacementPublication()
            return .unverifiedWrite
        }
        if observed.revision > preWriteRevision,
           Self.matchesSingleReplacement(
               observed: observed.source, preWrite: preWriteSource,
               range: plan.match.range, replacement: plan.replacement
           )
        {
            let admitted = controller.admitReplacementPublication(
                plan: plan, text: observed.source, revision: UInt64(observed.revision)
            )
            return admitted ? .replaced(plan) : .unverifiedWrite
        }
        controller.abandonReplacementPublication()
        if observed.revision == preWriteRevision, ExactSourceText.matches(observed.source, preWriteSource) {
            return .refused(.writeNotApplied)
        }
        controller.documentTextDidChange(text: observed.source, revision: UInt64(max(0, observed.revision)))
        return .unverifiedWrite
    }

    /// Verifies `observed == preWrite[0..<loc] + replacement + preWrite[maxRange...]` in exact UTF-16
    /// without allocating a full-document copy.
    private static func matchesSingleReplacement(
        observed: String, preWrite: String, range: NSRange, replacement: String
    ) -> Bool {
        let obsNS = observed as NSString
        let preNS = preWrite as NSString
        let repNS = replacement as NSString
        let expectedLen = preNS.length - range.length + repNS.length
        guard obsNS.length == expectedLen else { return false }
        if repNS.length > 0 {
            let obsRepRange = NSRange(location: range.location, length: repNS.length)
            if obsNS.compare(replacement, options: .literal, range: obsRepRange) != .orderedSame { return false }
        }
        if range.location > 0 {
            let prefixRange = NSRange(location: 0, length: range.location)
            if !ExactSourceText.matches(obsNS.substring(with: prefixRange), preNS.substring(with: prefixRange)) {
                return false
            }
        }
        let preSuffixStart = NSMaxRange(range)
        let suffixLen = preNS.length - preSuffixStart
        if suffixLen > 0 {
            let obsSuffix = NSRange(location: range.location + repNS.length, length: suffixLen)
            let preSuffix = NSRange(location: preSuffixStart, length: suffixLen)
            if !ExactSourceText.matches(obsNS.substring(with: obsSuffix), preNS.substring(with: preSuffix)) {
                return false
            }
        }
        return true
    }

    private func nativeBufferMatches(_ expected: String, in textView: STTextView) -> Bool {
        if MarkdownTextView.textStorage(of: textView) != nil {
            return MarkdownTextView.plainTextMatches(textView, expected)
        }
        return ExactSourceText.matches(textView.text ?? "", expected)
    }
}

// MARK: - Batch Replace Executor

@MainActor
extension MarkdownTextViewCoordinator {
    private struct BatchWriteContext {
        let slice: String
        let enclosing: NSRange
        let postSelection: NSRange
        let preWriteSource: String
        let preWriteRevision: Int
    }

    func performBatchReplace(
        _ command: EditorReplaceBatchCommand,
        in textView: STTextView
    ) -> EditorReplaceBatchOutcome {
        let prepared = command.prepared
        let source: String
        switch preflightBatchChecks(command, in: textView) {
        case let .failure(refusal): return .refused(refusal)
        case let .success(value): source = value
        }
        guard prepared.plan.changedCount > 0 else { return .noChanges(prepared.plan) }
        guard let enclosing = prepared.plan.enclosingRange, let slice = prepared.replacementSlice else {
            return .refused(.invalidPlan(.noCurrentMatch))
        }
        return commitBatchWrite(
            command: command, source: source, enclosing: enclosing, slice: slice, in: textView
        )
    }

    private func preflightBatchChecks(
        _ command: EditorReplaceBatchCommand,
        in textView: STTextView
    ) -> Result<String, EditorReplaceBatchRefusal> {
        guard !textView.hasMarkedText() else { return .failure(.markedText) }
        let source: String
        switch validatedBatchReplace(
            command.request, prepared: command.prepared, controller: command.controller, in: textView
        ) {
        case let .failure(refusal): return .failure(refusal)
        case let .success(value): source = value
        }
        if let refusal = command.recheck() { return .failure(refusal) }
        guard !textView.hasMarkedText() else { return .failure(.markedText) }
        guard command.authorization.allowsCommit() else { return .failure(.unauthorized) }
        if let refusal = command.recheck() { return .failure(refusal) }
        guard !textView.hasMarkedText() else { return .failure(.markedText) }
        return .success(source)
    }

    private func commitBatchWrite(
        command: EditorReplaceBatchCommand,
        source: String,
        enclosing: NSRange,
        slice: String,
        in textView: STTextView
    ) -> EditorReplaceBatchOutcome {
        let prepared = command.prepared
        let controller = command.controller
        let preWriteCaret = textView.selectedRange().location
        var preWriteRevision: Int?
        var suspendedPresentation = false
        var replaced = false
        let previousResetRevision = minimumReconciledHighlightRevision
        defer {
            if suspendedPresentation, !replaced {
                restoreFailedBatchPresentation(in: textView, previousResetRevision: previousResetRevision)
            }
        }
        let opened = performPreflightedTextMutation(in: textView) {
            guard let revision = currentInstalledSourceSnapshot?.revision else { return }
            preWriteRevision = revision
            controller.armReplacementPublication()
            suspendedPresentation = suspendBatchReplacePresentation(in: textView, enclosing: enclosing)
            insertAuthorizedBatch(
                BatchWriteContext(
                    slice: slice, enclosing: enclosing, postSelection: prepared.postSelection,
                    preWriteSource: source, preWriteRevision: revision
                ),
                in: textView
            )
        }
        guard opened, let preWriteRevision else {
            controller.abandonReplacementPublication()
            return .refused(.writerPreflightFailed)
        }
        guard let observed = currentInstalledSourceSnapshot else {
            controller.abandonReplacementPublication()
            return .unverifiedWrite
        }
        if observed.revision > preWriteRevision, ExactSourceText.matches(observed.source, prepared.expectedSource) {
            let admitted = controller.admitBatchReplacementPublication(.init(
                plan: prepared.plan, text: observed.source, revision: UInt64(observed.revision),
                preWriteCurrentMatch: command.request.session.currentMatch,
                preWriteCaretUTF16: preWriteCaret, mappedAnchorUTF16: prepared.postSelection.location
            ))
            replaced = admitted
            return admitted ? .replaced(prepared.plan) : .unverifiedWrite
        }
        controller.abandonReplacementPublication()
        if observed.revision == preWriteRevision, ExactSourceText.matches(observed.source, source) {
            return .refused(.writeNotApplied)
        }
        controller.documentTextDidChange(text: observed.source, revision: UInt64(max(0, observed.revision)))
        return .unverifiedWrite
    }

    private func validatedBatchReplace(
        _ request: EditorReplaceRequest,
        prepared: EditorReplacePreparedBatch,
        controller: EditorFindController,
        in textView: STTextView
    ) -> Result<String, EditorReplaceBatchRefusal> {
        guard request.documentIdentity == controller.documentBinding.identity,
              request.documentIdentity == currentDocumentIdentity
        else { return .failure(.staleIdentity) }
        guard let snapshot = currentInstalledSourceSnapshot,
              request.sourceRevision == controller.documentBinding.revision,
              request.sourceRevision == UInt64(snapshot.revision)
        else { return .failure(.staleRevision) }
        guard request.queryGeneration == controller.queryGeneration else { return .failure(.staleQueryGeneration) }
        guard controller.session == request.session else { return .failure(.staleSession) }
        guard !request.session.isTruncated else { return .failure(.invalidPlan(.truncatedSession)) }
        guard prepared.plan.query == request.session.query,
              ExactSourceText.matches(prepared.plan.replacement, request.replacement),
              prepared.plan.allRanges == request.session.matches.map(\.range),
              prepared.plan.totalCount == request.session.total
        else { return .failure(.staleSession) }
        guard nativeBufferMatches(snapshot.source, in: textView),
              ExactSourceText.matches(snapshot.source, controller.documentBinding.text),
              ExactSourceText.matches(snapshot.source, prepared.sourceSnapshot)
        else { return .failure(.staleRevision) }
        return .success(snapshot.source)
    }

    private func insertAuthorizedBatch(_ context: BatchWriteContext, in textView: STTextView) {
        textView.breakUndoCoalescing()
        let manager = textView.undoManager
        var openedUndoGroup = false
        var observedAppliedChange = false
        let priorSelection = textView.selectedRange()
        editingBehaviorGuard.isApplying = true
        let rejectedUndo = EditorReplaceRejectedWriteUndo(
            textView: textView, coordinator: self,
            preWriteSource: context.preWriteSource, preWriteRevision: context.preWriteRevision,
            onAppliedChange: {
                guard !openedUndoGroup else { return }
                observedAppliedChange = true
                manager?.beginUndoGrouping()
                openedUndoGroup = manager != nil
            }
        )
        rejectedUndo.guarding { textView.insertText(context.slice, replacementRange: context.enclosing) }
        editingBehaviorGuard.isApplying = false
        if !observedAppliedChange || rejectedUndo.didSuppressUndoRegistration {
            textView.textSelection = priorSelection
        } else {
            textView.textSelection = context.postSelection
            EditorReplaceBatchSelectionUndo(textView: textView).register(
                priorSelection: priorSelection, postSelection: context.postSelection
            )
        }
        if openedUndoGroup { manager?.endUndoGrouping() }
        textView.breakUndoCoalescing()
    }
}
