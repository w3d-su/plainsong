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
    func performBatchReplace(
        _ request: EditorReplaceRequest,
        prepared: EditorReplacePreparedBatch,
        authorization: EditorReplaceAuthorization,
        controller: EditorFindController,
        recheck: @MainActor () -> EditorReplaceBatchRefusal?,
        in textView: STTextView
    ) -> EditorReplaceBatchOutcome {
        guard !textView.hasMarkedText() else { return .refused(.markedText) }
        let source: String
        switch validatedBatchReplace(request, prepared: prepared, controller: controller, in: textView) {
        case let .failure(refusal): return .refused(refusal)
        case let .success(value): source = value
        }
        if let refusal = recheck() { return .refused(refusal) }
        guard !textView.hasMarkedText() else { return .refused(.markedText) }
        guard authorization.allowsCommit() else { return .refused(.unauthorized) }
        if let refusal = recheck() { return .refused(refusal) }
        guard !textView.hasMarkedText() else { return .refused(.markedText) }
        guard prepared.plan.changedCount > 0 else { return .noChanges(prepared.plan) }
        guard let enclosing = prepared.plan.enclosingRange, let slice = prepared.replacementSlice else {
            return .refused(.invalidPlan(.noCurrentMatch))
        }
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
                slice, enclosing: enclosing, postSelection: prepared.postSelection,
                preWriteSource: source, preWriteRevision: revision, in: textView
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
            let admitted = controller.admitBatchReplacementPublication(
                plan: prepared.plan, text: observed.source, revision: UInt64(observed.revision),
                preWriteCurrentMatch: request.session.currentMatch,
                preWriteCaretUTF16: preWriteCaret, mappedAnchorUTF16: prepared.postSelection.location
            )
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

    private func insertAuthorizedBatch(
        _ slice: String,
        enclosing: NSRange,
        postSelection: NSRange,
        preWriteSource: String,
        preWriteRevision: Int,
        in textView: STTextView
    ) {
        textView.breakUndoCoalescing()
        let manager = textView.undoManager
        var openedUndoGroup = false
        var observedAppliedChange = false
        let priorSelection = textView.selectedRange()
        editingBehaviorGuard.isApplying = true
        let rejectedUndo = EditorReplaceRejectedWriteUndo(
            textView: textView, coordinator: self,
            preWriteSource: preWriteSource, preWriteRevision: preWriteRevision,
            onAppliedChange: {
                guard !openedUndoGroup else { return }
                observedAppliedChange = true
                manager?.beginUndoGrouping()
                openedUndoGroup = manager != nil
            }
        )
        rejectedUndo.guarding { textView.insertText(slice, replacementRange: enclosing) }
        editingBehaviorGuard.isApplying = false
        if !observedAppliedChange || rejectedUndo.didSuppressUndoRegistration {
            textView.textSelection = priorSelection
        } else {
            textView.textSelection = postSelection
            EditorReplaceBatchSelectionUndo(textView: textView).register(
                priorSelection: priorSelection, postSelection: postSelection
            )
        }
        if openedUndoGroup { manager?.endUndoGrouping() }
        textView.breakUndoCoalescing()
    }
}

// MARK: - Replace Batch Spike Compatibility (`AppTests/EditorReplaceBatchSpikeAppTests`)

enum EditorReplaceBatchMechanism: String {
    case reverseOrderedNativeEdits, minimalEnclosingRange, fullDocument
}

struct EditorReplaceBatchRequest {
    let ranges: [NSRange]
    let replacement: String
    let isAuthorized: Bool
    let postSelection: NSRange?

    init(ranges: [NSRange], replacement: String, isAuthorized: Bool = true, postSelection: NSRange? = nil) {
        self.ranges = ranges
        self.replacement = replacement
        self.isAuthorized = isAuthorized
        self.postSelection = postSelection
    }
}

struct EditorReplaceBatchResult: Equatable {
    let applied: Bool
    let mechanism: EditorReplaceBatchMechanism
    let nativeEditCount: Int
}

enum EditorReplaceBatchSpikePlan: Equatable {
    case reverseOrderedNativeEdits
    case minimalEnclosingRange(range: NSRange, text: String)
    case fullDocument(text: String)
}

enum EditorReplaceBatchSpike {
    static func plan(
        source: String, ranges: [NSRange], replacement: String, mechanism: EditorReplaceBatchMechanism
    ) -> EditorReplaceBatchSpikePlan? {
        guard !ranges.isEmpty,
              let enclosing = EditorReplaceSourceConstruction.enclosingRange(of: ranges),
              let slice = EditorReplaceSourceConstruction.replacedSlice(
                  source, enclosing: enclosing, ranges: ranges, replacement: replacement
              )
        else { return nil }
        switch mechanism {
        case .reverseOrderedNativeEdits: return .reverseOrderedNativeEdits
        case .minimalEnclosingRange: return .minimalEnclosingRange(range: enclosing, text: slice)
        case .fullDocument:
            return EditorReplaceSourceConstruction.replacedSource(
                source, ranges: ranges, replacement: replacement
            ).map(EditorReplaceBatchSpikePlan.fullDocument)
        }
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func performReplaceBatchSpike(
        _ request: EditorReplaceBatchRequest,
        using mechanism: EditorReplaceBatchMechanism,
        in textView: STTextView
    ) -> EditorReplaceBatchResult {
        let source = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        guard request.isAuthorized,
              let plan = EditorReplaceBatchSpike.plan(
                  source: source, ranges: request.ranges, replacement: request.replacement, mechanism: mechanism
              )
        else { return EditorReplaceBatchResult(applied: false, mechanism: mechanism, nativeEditCount: 0) }
        var editCount = 0
        let applied = performPreflightedTextMutation(in: textView) {
            textView.breakUndoCoalescing()
            let manager = textView.undoManager
            manager?.beginUndoGrouping()
            defer { manager?.endUndoGrouping() }
            let priorSelection = textView.selectedRange()
            manager?.registerUndo(withTarget: textView) { view in
                MainActor.assumeIsolated { view.textSelection = priorSelection }
            }
            editingBehaviorGuard.isApplying = true
            switch plan {
            case .reverseOrderedNativeEdits:
                for range in request.ranges.reversed() {
                    textView.insertText(request.replacement, replacementRange: range)
                    editCount += 1
                }
            case let .minimalEnclosingRange(range, text):
                textView.insertText(text, replacementRange: range); editCount += 1
            case let .fullDocument(text):
                textView.insertText(text, replacementRange: NSRange(location: 0, length: (source as NSString).length))
                editCount += 1
            }
            editingBehaviorGuard.isApplying = false
            if let post = request.postSelection {
                textView.textSelection = post
                EditorReplaceBatchSelectionUndo(textView: textView).register(
                    priorSelection: priorSelection, postSelection: post
                )
            }
        }
        return EditorReplaceBatchResult(applied: applied && editCount > 0, mechanism: mechanism, nativeEditCount: editCount)
    }
}
