import Darwin
import EditorKit
import Foundation
import MarkdownCore

enum EditorReplaceBatchCommandResult: Equatable {
    case ineligible(EditorReplaceIneligibility)
    case refused(EditorReplaceAuthorizationRefusal)
    case notDelivered(EditorReplaceDeliveryRefusal)
    case invalidPlan(EditorReplacePlanRefusal)
    case cancelled
    case superseded
    case markedText
    case delivered(EditorReplaceBatchOutcome)
}

private enum EditorReplaceAllPlanCheck {
    case ready(EditorReplacePlan)
    case refused(EditorReplaceBatchCommandResult)
}

private struct EditorReplaceBatchCapture {
    let plan: EditorReplacePlan
    let invocation: EditorReplaceInvocation
    let actionID: UInt64
    let replacementGeneration: UInt64
    let navigationGeneration: UInt64
}

@MainActor
extension AppState {
    /// PR H's replacement field uses this even when a value returns A -> B -> A.
    func setEditorReplaceReplacement(_ value: String) {
        if editorFindHost.replaceBatch.setReplacement(value) {
            advanceEditorReplaceAuthorityGeneration()
        }
    }

    func cancelEditorReplaceAll() {
        editorFindHost.replaceBatch.cancel()
        advanceEditorReplaceAuthorityGeneration()
    }

    // Two phases: a bounded worker prepares B1, then one synchronous turn commits it.
    // Missing/recomputing sessions never retain an intent for a future Find result.
    // swiftlint:disable:next function_body_length
    func performEditorReplaceAll(
        replacement: String,
        invocation: EditorReplaceInvocation = .menu
    ) async -> EditorReplaceBatchCommandResult {
        let host = editorFindHost
        host.traceReplaceBarAction("performReplaceAllEntered invocation=\(invocation)")
        setEditorReplaceReplacement(replacement)
        let plan: EditorReplacePlan
        switch planEditorReplaceAll(replacement: replacement) {
        case let .refused(result):
            host.traceReplaceBarAction("replaceAllReturn \(result.replaceBatchTraceSummary)")
            return result
        case let .ready(value): plan = value
        }

        let state = editorFindHost.replaceBatch
        let previousTask = state.preparationTask
        let token = state.begin(total: plan.request.session.total)
        host.traceReplaceBarAction(
            "batchBegin total=\(plan.request.session.total) actionID=\(state.actionID) "
                + "previousTask=\(previousTask != nil)"
        )
        let capture = EditorReplaceBatchCapture(
            plan: plan, invocation: invocation, actionID: state.actionID,
            replacementGeneration: state.replacementGeneration,
            navigationGeneration: editorNavigationGeneration
        )
        let observation = EditorReplaceCommandDispatcher.observeBatchSelectionChanges { [weak self] in
            self?.advanceEditorReplaceAuthorityGeneration()
            token.cancel()
        }
        defer { observation?.stop() }
        let request = plan.request
        let source = editorFindHost.controller.documentBinding.text
        let selection = plan.editorStamp.selection
        let hook = state.onChunkForTesting
        let began = ContinuousClock.now
        // Drain any cancelled predecessor before spawning a new detached worker so rapid
        // repeated triggers never chain N workers retaining N copies of `source`.
        if let previousTask {
            host.traceReplaceBarAction("workerWaitingOnPrevious actionID=\(capture.actionID)")
            _ = await withTaskCancellationHandler {
                await previousTask.value
            } onCancel: {
                token.cancel()
            }
            host.traceReplaceBarAction("workerPreviousDrained actionID=\(capture.actionID)")
            if token.isCancelled || Task.isCancelled || !isCurrentEditorReplaceBatch(capture) {
                observation?.stop()
                let earlyResult = finishEditorReplaceBatchPreparation(
                    .failure(.cancelled),
                    capture: capture,
                    token: token
                )
                host.traceReplaceBarAction("replaceAllFinished result=\(earlyResult.replaceBatchTraceSummary)")
                state.finish(action: capture.actionID, result: earlyResult)
                return earlyResult
            }
        }
        let worker = Task.detached(priority: .userInitiated) { [weak self] in
            host.traceReplaceBarActionOffMain("workerEnteringPrepare actionID=\(capture.actionID)")
            let ranOffMain = pthread_main_np() == 0
            let result = EditorReplaceBatchPreparation.prepare(
                session: request.session, source: source,
                replacement: request.replacement, selection: selection,
                isCancelled: { token.isCancelled },
                onChunk: { chunk in hook?(chunk) },
                progress: { progress in
                    Task { @MainActor [weak self] in
                        guard let appState = self, appState.isCurrentEditorReplaceBatch(capture), state.isPreparing,
                              progress.completedMatchCount > (state.progress.last?.completedMatchCount ?? 0)
                        else { return }
                        state.progress.append(progress)
                        state.onProgressForTesting?(progress)
                    }
                }
            )
            await MainActor.run {
                if state.actionID == capture.actionID {
                    state.lastPreparationRanOffMain = ranOffMain
                }
            }
            return result
        }
        state.preparationTask = worker
        state.preparationActionID = capture.actionID
        let prepared = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            token.cancel()
        }
        host.traceReplaceBarAction(
            "workerPrepared actionID=\(capture.actionID) cancelled=\(token.isCancelled) "
                + "prepared=\(prepared.replaceBatchTraceSummary)"
        )
        if state.preparationActionID == capture.actionID {
            state.preparationMilliseconds = elapsedMilliseconds(since: began)
        }
        if case let .success(preparedBatch) = prepared, !token.isCancelled, isCurrentEditorReplaceBatch(capture) {
            await presentEditorReplaceApplying(state, totalMatches: preparedBatch.plan.totalCount)
        }
        // The selection observer covers the frame above; the final recheck takes over from here.
        observation?.stop()
        let result = finishEditorReplaceBatchPreparation(prepared, capture: capture, token: token)
        host.traceReplaceBarAction("replaceAllFinished result=\(result.replaceBatchTraceSummary)")
        // Only the current action clears its Applying frame inside `finish`.
        state.finish(action: capture.actionID, result: result)
        return result
    }

    /// Every pre-worker refusal of `performEditorReplaceAll`, before a task or progress
    /// starts. The stale-capture check still refreshes the Find counter, as before.
    private func planEditorReplaceAll(
        replacement: String
    ) -> EditorReplaceAllPlanCheck {
        let plan: EditorReplacePlan
        switch makeEditorReplacePlan(replacement: replacement) {
        case let .failure(.ineligible(reason)): return .refused(.ineligible(reason))
        case let .failure(.noKeyWindowEditor(reason)): return .refused(.notDelivered(reason))
        case let .success(value): plan = value
        }
        if editorReplaceHasMarkedText(for: plan) {
            return .refused(.markedText)
        }
        if case let .refused(reason) = editorReplaceAuthorizationDecision(for: plan.stamp, session: plan.session) {
            return .refused(.refused(reason))
        }
        if plan.request.session.isTruncated {
            return .refused(.invalidPlan(.truncatedSession))
        }
        if plan.request.session.total == 0 {
            return .refused(.invalidPlan(.emptySession))
        }
        guard plan.request.sourceRevision == editorFindHost.controller.documentBinding.revision,
              plan.request.sourceRevision == UInt64(max(0, shownSession.version)),
              plan.request.documentIdentity == activeEditorDocumentIdentity
        else {
            refreshEditorFindCounterFromAppSource()
            return .refused(.superseded)
        }
        return .ready(plan)
    }

    /// Shows `Applying…` (Cancel withdrawn) and yields one frame so it can render when the
    /// batch is large enough to be perceptible (or when test seams observe the Applying frame).
    /// This is before the final recheck, where the no-suspension rule starts: anything that
    /// changes during the frame — an edit, selection, fence, close, or composition — still fails it.
    private func presentEditorReplaceApplying(
        _ state: EditorReplaceBatchRuntime,
        totalMatches: Int
    ) async {
        let shouldYieldApplyingFrame = totalMatches >= 50
            || state.didBeginApplyingForTesting != nil
            || state.applyingFrameDidElapseForTesting != nil
            || state.willCommitForTesting != nil
        guard shouldYieldApplyingFrame else { return }
        state.beginApplying()
        objectWillChange.send()
        editorFindHost.traceReplaceBarAction("applyingPublished")
        try? await Task.sleep(nanoseconds: Self.editorReplaceApplyingFrameNanoseconds)
        editorFindHost.traceReplaceBarAction("applyingFrameElapsed")
        if let applyingFrameDidElapse = state.applyingFrameDidElapseForTesting {
            await applyingFrameDidElapse()
        }
    }

    /// One display frame at 60 Hz.
    static let editorReplaceApplyingFrameNanoseconds: UInt64 = 16_000_000

    private func finishEditorReplaceBatchPreparation(
        _ prepared: Result<EditorReplacePreparedBatch, EditorReplaceBatchPreparationFailure>,
        capture: EditorReplaceBatchCapture,
        token: EditorReplaceBatchCancellation
    ) -> EditorReplaceBatchCommandResult {
        let state = editorFindHost.replaceBatch
        let result: EditorReplaceBatchCommandResult
        if token.wasExplicitlyCancelled {
            result = .cancelled
        } else if Task.isCancelled {
            // Caller cancellation supersedes via the same App generation after drain.
            if state.actionID == capture.actionID {
                cancelEditorReplaceAll()
            }
            result = .cancelled
        } else if !isCurrentEditorReplaceBatch(capture) {
            result = .superseded
        } else {
            switch prepared {
            case .failure(.cancelled): result = .cancelled
            case let .failure(.invalidPlan(reason)): result = .invalidPlan(reason)
            case let .success(batch): result = commitEditorReplaceBatch(batch, capture: capture)
            }
        }
        return result
    }

    private func isCurrentEditorReplaceBatch(_ capture: EditorReplaceBatchCapture) -> Bool {
        let state = editorFindHost.replaceBatch
        let controller = editorFindHost.controller
        return state.actionID == capture.actionID
            && state.replacementGeneration == capture.replacementGeneration
            && editorNavigationGeneration == capture.navigationGeneration
            && capture.plan.stamp == currentEditorReplaceAuthorityStamp(for: shownSession)
            && controller.queryGeneration == capture.plan.request.queryGeneration
            && controller.documentBinding.identity == capture.plan.request.documentIdentity
            && controller.documentBinding.revision == capture.plan.request.sourceRevision
            && controller.session == capture.plan.request.session
            && EditorReplaceCommandDispatcher.captureKeyWindowEditorStamp() == .success(capture.plan.editorStamp)
    }

    // No await from this recheck through authorization, writer preflight and native insert.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func commitEditorReplaceBatch(
        _ batch: EditorReplacePreparedBatch,
        capture: EditorReplaceBatchCapture
    ) -> EditorReplaceBatchCommandResult {
        let state = editorFindHost.replaceBatch
        // From here to the native insert there is no suspension.
        editorFindHost.traceReplaceBarAction("willCommit")
        state.willCommitForTesting?()
        guard isCurrentEditorReplaceBatch(capture) else { return .superseded }
        let record = EditorReplaceAuthorizationRecord()
        editorFindHost.replaceAuthority.lastAuthorizationRecord = record
        let plan = capture.plan
        let decision = editorReplaceAuthorizationDecision(for: plan.stamp, session: plan.session)
        record.note(.validation, decision)
        guard case .allowed = decision, let session = plan.session else {
            return .refused(record.refusal ?? .notCurrentSession)
        }
        let command = EditorReplaceBatchCommand(
            request: plan.request, prepared: batch,
            authorization: makeEditorReplaceCommitAuthorization(stamp: plan.stamp, session: session, record: record),
            controller: editorFindHost.controller, editorStamp: plan.editorStamp,
            installations: liveEditorDocumentBindingInstallations(for: session),
            recheck: { [weak self] in
                guard let self, isCurrentEditorReplaceBatch(capture) else { return .superseded }
                if editorFindHost.replaceMarkedTextOwners.hasMarkedText(in: plan.editorStamp.window) {
                    return .markedText
                }
                return nil
            }
        )
        // Preparation cancellation is no longer consulted once native committing begins.
        state.isPreparing = false
        let began = ContinuousClock.now
        var delivery = EditorReplaceCommandDispatcher.sendBatch(command)
        if delivery == EditorReplaceBatchDelivery.notDelivered(.noEditorOnResponderChain),
           capture.invocation == .barControl || isEditorFindCommandContextActive()
        {
            delivery = EditorReplaceCommandDispatcher.sendBatchToKeyWindowEditor(command)
        }
        state.commitMilliseconds = elapsedMilliseconds(since: began)
        switch delivery {
        case .notDelivered(.staleEditorStamp): return .superseded
        case let .notDelivered(reason): return .notDelivered(reason)
        case .delivered(.refused(.unauthorized)): return .refused(record.refusal ?? .authoritySuperseded)
        case .delivered(.refused(.markedText)): return .markedText
        case .delivered(.refused(.superseded)): return .superseded
        case let .delivered(.refused(.invalidPlan(reason))): return .invalidPlan(reason)
        case .delivered(.refused(.staleIdentity)), .delivered(.refused(.staleRevision)),
             .delivered(.refused(.staleQueryGeneration)), .delivered(.refused(.staleSession)):
            refreshEditorFindCounterFromAppSource()
            return .superseded
        case let .delivered(outcome):
            switch outcome {
            case .refused(.writerPreflightFailed), .refused(.writeNotApplied), .unverifiedWrite:
                refreshEditorFindCounterFromAppSource()
            default: break
            }
            return .delivered(outcome)
        }
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
    }
}

/// Trace-safe summaries (handoff 27c): case names and counts only — never source strings,
/// snapshots, or range arrays, which on the large fixtures made one trace entry megabytes.
extension EditorReplaceBatchPlan {
    var replaceBatchTraceSummary: String {
        "changed=\(changedCount) total=\(totalCount) projectedUTF16=\(projectedUTF16Length)"
    }
}

extension Result where Success == EditorReplacePreparedBatch, Failure == EditorReplaceBatchPreparationFailure {
    var replaceBatchTraceSummary: String {
        switch self {
        case let .success(batch):
            "success(\(batch.plan.replaceBatchTraceSummary) postSelection=\(batch.postSelection))"
        case let .failure(failure):
            "failure(\(failure))"
        }
    }
}

extension EditorReplaceBatchOutcome {
    var replaceBatchTraceSummary: String {
        switch self {
        case let .noChanges(plan): "noChanges(\(plan.replaceBatchTraceSummary))"
        case let .replaced(plan): "replaced(\(plan.replaceBatchTraceSummary))"
        case .unverifiedWrite: "unverifiedWrite"
        case let .refused(reason): "refused(\(reason))"
        }
    }
}

extension EditorReplaceBatchCommandResult {
    var replaceBatchTraceSummary: String {
        switch self {
        case let .ineligible(reason): "ineligible(\(reason))"
        case let .refused(reason): "refused(\(reason))"
        case let .notDelivered(reason): "notDelivered(\(reason))"
        case let .invalidPlan(reason): "invalidPlan(\(reason))"
        case .cancelled: "cancelled"
        case .superseded: "superseded"
        case .markedText: "markedText"
        case let .delivered(outcome): "delivered(\(outcome.replaceBatchTraceSummary))"
        }
    }
}
