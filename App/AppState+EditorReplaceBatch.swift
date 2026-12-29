import Darwin
import EditorKit
import Foundation
import MarkdownCore

enum EditorReplaceBatchCommandResult: Equatable {
    case ineligible(EditorReplaceIneligibility), refused(EditorReplaceAuthorizationRefusal)
    case notDelivered(EditorReplaceDeliveryRefusal), invalidPlan(EditorReplacePlanRefusal)
    case cancelled, superseded, markedText, delivered(EditorReplaceBatchOutcome)

    var replaceBatchTraceSummary: String {
        switch self {
        case let .ineligible(reason): "ineligible(\(reason))"
        case let .refused(reason): "refused(\(reason))"
        case let .notDelivered(reason): "notDelivered(\(reason))"
        case let .invalidPlan(reason): "invalidPlan(\(reason))"
        case .cancelled: "cancelled"
        case .superseded: "superseded"
        case .markedText: "markedText"
        case let .delivered(.noChanges(pl)): "delivered(noChanges(changed=\(pl.changedCount) total=\(pl.totalCount)))"
        case let .delivered(.replaced(pl)): "delivered(replaced(changed=\(pl.changedCount) total=\(pl.totalCount)))"
        case .delivered(.unverifiedWrite): "delivered(unverifiedWrite)"
        case let .delivered(.refused(reason)): "delivered(refused(\(reason)))"
        }
    }
}

private extension Result where Success == EditorReplacePreparedBatch, Failure == EditorReplaceBatchPreparationFailure {
    var replaceBatchTraceSummary: String {
        switch self {
        case let .success(batch):
            "success(changed=\(batch.plan.changedCount) total=\(batch.plan.totalCount)"
                + " postSelection=\(batch.postSelection))"
        case let .failure(failure): "failure(\(failure))"
        }
    }
}

private struct EditorReplaceBatchCapture {
    let plan: EditorReplacePlan; let invocation: EditorReplaceInvocation
    let actionID, replacementGeneration, navigationGeneration: UInt64
}

@MainActor
extension AppState {
    func setEditorReplaceReplacement(_ value: String) {
        if editorFindHost.replaceBatch.setReplacement(value) { advanceEditorReplaceAuthorityGeneration() }
    }

    func cancelEditorReplaceAll() {
        editorFindHost.replaceBatch.cancellation?.cancel(explicit: true)
        editorFindHost.replaceBatch.supersede(); advanceEditorReplaceAuthorityGeneration()
    }

    // swiftlint:disable:next function_body_length
    func performEditorReplaceAll(
        replacement: String, invocation: EditorReplaceInvocation = .menu
    ) async -> EditorReplaceBatchCommandResult {
        let host = editorFindHost; host.traceReplaceBarAction("performReplaceAllEntered invocation=\(invocation)")
        setEditorReplaceReplacement(replacement)
        let plan: EditorReplacePlan
        switch planEditorReplaceAll(replacement: replacement) {
        case let .refused(res): host
            .traceReplaceBarAction("replaceAllReturn \(res.replaceBatchTraceSummary)"); return res
        case let .ready(val): plan = val
        }
        let state = host.replaceBatch, previousTask = state.preparationTask
        let token = state.begin(total: plan.request.session.total)
        let capture = EditorReplaceBatchCapture(
            plan: plan, invocation: invocation, actionID: state.actionID,
            replacementGeneration: state.replacementGeneration, navigationGeneration: editorNavigationGeneration
        )
        let obs = EditorReplaceCommandDispatcher.observeBatchSelectionChanges { [weak self] in
            self?.advanceEditorReplaceAuthorityGeneration(); token.cancel()
        }
        defer { obs?.stop() }
        let req = plan.request, src = host.controller.documentBinding.text
        let sel = plan.editorStamp.selection, hook = state.onChunkForTesting, began = ContinuousClock.now
        if let previousTask {
            _ = await withTaskCancellationHandler { await previousTask.value } onCancel: { token.cancel() }
            if token.isCancelled || Task.isCancelled || !isCurrentEditorReplaceBatch(capture) {
                obs?.stop()
                let early = finishBatchPreparation(.failure(.cancelled), capture: capture, token: token)
                host.traceReplaceBarAction("replaceAllFinished result=\(early.replaceBatchTraceSummary)")
                state.finish(action: capture.actionID, result: early); return early
            }
        }
        let worker = Task.detached(priority: .userInitiated) { [weak self] in
            let ranOffMain = pthread_main_np() == 0
            let result = EditorReplaceBatchPreparation.prepare(
                session: req.session, source: src, replacement: req.replacement, selection: sel,
                isCancelled: { token.isCancelled }, onChunk: { hook?($0) },
                progress: { prog in
                    Task { @MainActor [weak self] in
                        guard let app = self, app.isCurrentEditorReplaceBatch(capture), state.isPreparing,
                              prog.completedMatchCount > (state.progress.last?.completedMatchCount ?? 0) else { return }
                        state.progress.append(prog); state.onProgressForTesting?(prog)
                    }
                }
            )
            await MainActor
                .run { if state.actionID == capture.actionID { state.lastPreparationRanOffMain = ranOffMain } }
            return result
        }
        state.preparationTask = worker; state.preparationActionID = capture.actionID
        let prepared = await withTaskCancellationHandler { await worker.value } onCancel: { token.cancel() }
        host.traceReplaceBarAction(
            "workerPrepared actionID=\(capture.actionID) cancelled=\(token.isCancelled)"
                + " prepared=\(prepared.replaceBatchTraceSummary)"
        )
        if state.preparationActionID == capture.actionID { state.preparationMilliseconds = elapsedMs(since: began) }
        if case let .success(batch) = prepared, !token.isCancelled, isCurrentEditorReplaceBatch(capture),
           batch.plan.totalCount >= 50 || state.didBeginApplyingForTesting != nil
           || state.applyingFrameDidElapseForTesting != nil || state.willCommitForTesting != nil
        {
            state.beginApplying(); objectWillChange.send(); host.traceReplaceBarAction("applyingPublished")
            try? await Task.sleep(nanoseconds: 16_000_000)
            if let elapsedHook = state.applyingFrameDidElapseForTesting { await elapsedHook() }
        }
        obs?.stop()
        let result = finishBatchPreparation(prepared, capture: capture, token: token)
        host.traceReplaceBarAction("replaceAllFinished result=\(result.replaceBatchTraceSummary)")
        state.finish(action: capture.actionID, result: result); return result
    }

    private enum PlanCheck { case ready(EditorReplacePlan), refused(EditorReplaceBatchCommandResult) }

    private func planEditorReplaceAll(replacement: String) -> PlanCheck {
        let plan: EditorReplacePlan
        switch makeEditorReplacePlan(replacement: replacement) {
        case let .failure(.ineligible(reason)): return .refused(.ineligible(reason))
        case let .failure(.noKeyWindowEditor(reason)): return .refused(.notDelivered(reason))
        case let .success(value): plan = value
        }
        if editorReplaceHasMarkedText(for: plan) { return .refused(.markedText) }
        if case let .refused(reason) = editorReplaceAuthorizationDecision(for: plan.stamp, session: plan.session) {
            return .refused(.refused(reason))
        }
        if plan.request.session.isTruncated { return .refused(.invalidPlan(.truncatedSession)) }
        if plan.request.session.total == 0 { return .refused(.invalidPlan(.emptySession)) }
        guard plan.request.sourceRevision == editorFindHost.controller.documentBinding.revision,
              plan.request.sourceRevision == UInt64(max(0, shownSession.version)),
              plan.request.documentIdentity == activeEditorDocumentIdentity
        else { refreshEditorFindCounterFromAppSource(); return .refused(.superseded) }
        return .ready(plan)
    }

    private func finishBatchPreparation(
        _ prepared: Result<EditorReplacePreparedBatch, EditorReplaceBatchPreparationFailure>,
        capture: EditorReplaceBatchCapture, token: EditorReplaceBatchCancellation
    ) -> EditorReplaceBatchCommandResult {
        if token.wasExplicitlyCancelled { return .cancelled }
        if Task.isCancelled {
            if editorFindHost.replaceBatch.actionID == capture.actionID { cancelEditorReplaceAll() }
            return .cancelled
        }
        guard isCurrentEditorReplaceBatch(capture) else { return .superseded }
        switch prepared {
        case .failure(.cancelled): return .cancelled
        case let .failure(.invalidPlan(reason)): return .invalidPlan(reason)
        case let .success(batch): return commitEditorReplaceBatch(batch, capture: capture)
        }
    }

    private func isCurrentEditorReplaceBatch(_ capture: EditorReplaceBatchCapture) -> Bool {
        let state = editorFindHost.replaceBatch, ctrl = editorFindHost.controller, req = capture.plan.request
        return state.actionID == capture.actionID && state.replacementGeneration == capture.replacementGeneration
            && editorNavigationGeneration == capture.navigationGeneration
            && capture.plan.stamp == currentEditorReplaceAuthorityStamp(for: shownSession)
            && ctrl.queryGeneration == req.queryGeneration && ctrl.documentBinding.identity == req.documentIdentity
            && ctrl.documentBinding.revision == req.sourceRevision && ctrl.session == req.session
            && EditorReplaceCommandDispatcher.captureKeyWindowEditorStamp() == .success(capture.plan.editorStamp)
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func commitEditorReplaceBatch(
        _ batch: EditorReplacePreparedBatch, capture: EditorReplaceBatchCapture
    ) -> EditorReplaceBatchCommandResult {
        let host = editorFindHost, state = host.replaceBatch, plan = capture.plan
        host.traceReplaceBarAction("willCommit"); state.willCommitForTesting?()
        guard isCurrentEditorReplaceBatch(capture) else { return .superseded }
        let record = EditorReplaceAuthorizationRecord(); host.replaceAuthority.lastAuthorizationRecord = record
        let dec = editorReplaceAuthorizationDecision(for: plan.stamp, session: plan.session)
        record.note(.validation, dec)
        guard case .allowed = dec,
              let session = plan.session else { return .refused(record.refusal ?? .notCurrentSession) }
        let command = EditorReplaceBatchCommand(
            request: plan.request, prepared: batch,
            authorization: makeEditorReplaceCommitAuthorization(stamp: plan.stamp, session: session, record: record),
            controller: host.controller, editorStamp: plan.editorStamp,
            installations: liveEditorDocumentBindingInstallations(for: session),
            recheck: { [weak self] in
                guard let self, isCurrentEditorReplaceBatch(capture) else { return .superseded }
                return host.replaceMarkedTextOwners.hasMarkedText(in: plan.editorStamp.window) ? .markedText : nil
            }
        )
        state.isPreparing = false
        let began = ContinuousClock.now
        var delivery = EditorReplaceCommandDispatcher.sendBatch(command)
        if delivery == .notDelivered(.noEditorOnResponderChain),
           capture.invocation == .barControl || isEditorFindCommandContextActive()
        { delivery = EditorReplaceCommandDispatcher.sendBatchToKeyWindowEditor(command) }
        state.commitMilliseconds = elapsedMs(since: began)
        switch delivery {
        case .notDelivered(.staleEditorStamp), .delivered(.refused(.superseded)): return .superseded
        case let .notDelivered(reason): return .notDelivered(reason)
        case .delivered(.refused(.unauthorized)): return .refused(record.refusal ?? .authoritySuperseded)
        case .delivered(.refused(.markedText)): return .markedText
        case let .delivered(.refused(.invalidPlan(reason))): return .invalidPlan(reason)
        case .delivered(.refused(.staleIdentity)), .delivered(.refused(.staleRevision)),
             .delivered(.refused(.staleQueryGeneration)), .delivered(.refused(.staleSession)):
            refreshEditorFindCounterFromAppSource(); return .superseded
        case let .delivered(outcome):
            switch outcome {
            case .refused(.writerPreflightFailed), .refused(.writeNotApplied), .unverifiedWrite:
                refreshEditorFindCounterFromAppSource()
            default: break
            }
            return .delivered(outcome)
        }
    }

    private func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let dt = start.duration(to: .now).components
        return Double(dt.seconds) * 1000 + Double(dt.attoseconds) / 1e15
    }
}

struct EditorReplaceStatus: Equatable {
    enum Kind: Equatable { case result, refusal, blocked, overflow }
    let kind: Kind; let text: String; var blockedReason: EditorReplaceAuthorizationRefusal?
    var isTransient: Bool {
        blockedReason == .externalObservationPending
    }
}

enum EditorReplaceStatusText {
    static let applying = "Applying…", overflow = "More than 10,000 matches; narrow the search."
    private static let marked = "Finish text input before replacing", updating = "The search is updating; try again"
    private static let notReady = "The editor was not ready; try again", notApplied = "The change was not applied"
    private static let interrupted = res("Replace All stopped because the search or document changed")
    private static let unverified = res("The document changed during Replace; check the result")
    private static func ref(_ text: String) -> EditorReplaceStatus {
        .init(kind: .refusal, text: text)
    }

    private static func res(_ text: String) -> EditorReplaceStatus {
        .init(kind: .result, text: text)
    }

    static func progress(_ activity: EditorReplaceActivity) -> String? {
        switch activity {
        case .idle: nil
        case let .preparing(done, total): "Preparing \(done) / \(total)"
        case .applying: applying
        }
    }

    static func fieldError(_ validity: EditorReplaceValueValidity) -> String? {
        switch validity {
        case .valid: nil
        case .exceedsMaximumUTF16Length:
            "Replacement is too long: the limit is \(EditorReplaceLimits.maximumReplacementUTF16Length) "
                + "text units, and most emoji count as 2"
        case .containsNewline: "Replacement must be a single line"
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func status(for result: EditorReplaceCommandResult) -> EditorReplaceStatus? {
        switch result {
        case .ineligible(.findBarHidden), .ineligible(.replaceRowCollapsed): ref("Show Find and Replace first")
        case .ineligible(.noFindSession), .delivered(.refused(.staleIdentity)), .delivered(.refused(.staleRevision)),
             .delivered(.refused(.staleQueryGeneration)), .delivered(.refused(.staleSession)): ref(updating)
        case .markedText, .delivered(.refused(.markedText)): ref(marked)
        case let .refused(reason): blocked(reason)
        case .delivered(.refused(.unauthorized)): blocked(.authoritySuperseded)
        case .notDelivered: ref("Replace needs this window’s editor")
        case .delivered(.navigatedToCurrentMatch): nil
        case .delivered(.replaced): res("Replaced 1 match")
        case .delivered(.advancedIdentical): res("No changes")
        case .delivered(.unverifiedWrite): unverified
        case .delivered(.refused(.noCurrentMatch)): ref("No current match; use Find Next first")
        case .delivered(.refused(.wysiwygRangeNotRevealed)):
            ref("The match is still hidden; Replace again once it is shown")
        case let .delivered(.refused(.invalidPlan(plan))): planRefusal(plan)
        case .delivered(.refused(.writerPreflightFailed)): ref(notReady)
        case .delivered(.refused(.writeNotApplied)): ref(notApplied)
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func status(for result: EditorReplaceBatchCommandResult) -> EditorReplaceStatus? {
        switch result {
        case .ineligible(.findBarHidden), .ineligible(.replaceRowCollapsed): ref("Show Find and Replace first")
        case .ineligible(.noFindSession), .delivered(.refused(.staleIdentity)), .delivered(.refused(.staleRevision)),
             .delivered(.refused(.staleQueryGeneration)), .delivered(.refused(.staleSession)): ref(updating)
        case let .refused(reason): blocked(reason)
        case .delivered(.refused(.unauthorized)): blocked(.authoritySuperseded)
        case .notDelivered: ref("Replace All needs this window’s editor")
        case let .invalidPlan(reason), let .delivered(.refused(.invalidPlan(reason))): planRefusal(reason)
        case .cancelled: res("Replace All cancelled")
        case .superseded, .delivered(.refused(.superseded)): interrupted
        case .markedText, .delivered(.refused(.markedText)): ref(marked)
        case .delivered(.noChanges): res("No changes")
        case let .delivered(.replaced(plan)): res("Changed \(plan.changedCount) of \(plan.totalCount) matches")
        case .delivered(.unverifiedWrite): unverified
        case .delivered(.refused(.writerPreflightFailed)): ref(notReady)
        case .delivered(.refused(.writeNotApplied)): ref(notApplied)
        }
    }

    static func blocked(_ reason: EditorReplaceAuthorizationRefusal) -> EditorReplaceStatus {
        let text = switch reason {
        case .notCurrentSession, .authoritySuperseded: "Replace was interrupted; try again"
        case .externalObservationPending: "Checking the file for outside changes; try again in a moment"
        case .externalChangeAwaitingChoice: "The file changed on disk; choose Reload or Keep Mine first"
        case .externalResolutionSuspended, .externalResolutionInFlight, .liveEditorConvergencePending:
            "The file is reloading; Replace waits until it finishes"
        case .indeterminateWriteQuarantine: "A save could not be confirmed; resolve the file before replacing"
        case .workspaceMutationWriteFence: "A file operation is in progress; Replace waits until it finishes"
        case .indeterminateWorkspaceMutation: "A file operation could not be confirmed; Replace is unavailable"
        case .detachedRecoveryAuthority: "The file is missing or detached; Replace is unavailable"
        case .pendingEditorSource: "The editor is still publishing changes; try again"
        }
        return .init(kind: .blocked, text: text, blockedReason: reason)
    }

    private static func planRefusal(_ reason: EditorReplacePlanRefusal) -> EditorReplaceStatus {
        switch reason {
        case let .invalidReplacement(validity): ref(fieldError(validity) ?? updating)
        case .emptySession: ref("No matches")
        case .noCurrentMatch: ref("No current match; use Find Next first")
        case .truncatedSession: .init(kind: .overflow, text: overflow)
        case .projectedLengthOverflow: ref("The result would be too large")
        }
    }
}
