import AppKit
import EditorKit
import Foundation
import MarkdownCore

struct EditorReplaceAuthorityStamp: Equatable {
    let generation: UInt64
    let session: ObjectIdentifier
    let sourceRevision: Int
}

@MainActor
final class EditorReplaceAuthorityState {
    private(set) var generation: UInt64 = 0
    var lastAuthorizationRecord: EditorReplaceAuthorizationRecord?
    var willCheckCommitForTesting: (() -> Void)?
    var onAdvance: ((_ fileID: StaticString, _ line: UInt) -> Void)?

    private struct AdvanceObserver { weak var owner: AnyObject?; let body: (StaticString, UInt) -> Void }
    private var advanceObservers: [ObjectIdentifier: AdvanceObserver] = [:]
    var advanceObserverCount: Int {
        advanceObservers.count
    }

    private var keyWindowObservation: EditorReplaceKeyWindowObservation?

    func observeAdvances(from owner: AnyObject, body: @escaping (StaticString, UInt) -> Void) {
        advanceObservers = advanceObservers.filter { $0.value.owner != nil }
        advanceObservers[ObjectIdentifier(owner)] = AdvanceObserver(owner: owner, body: body)
    }

    func advance(fileID: StaticString = #fileID, line: UInt = #line) {
        precondition(generation < .max, "Replace authority generation exhausted")
        generation += 1
        for observer in advanceObservers.values where observer.owner != nil {
            observer.body(fileID, line)
        }
        onAdvance?(fileID, line)
    }

    func observeKeyWindowChangesIfNeeded() {
        guard keyWindowObservation == nil else { return }
        keyWindowObservation = EditorReplaceKeyWindowObservation { [weak self] in self?.advance() }
    }
}

private final class EditorReplaceKeyWindowObservation: @unchecked Sendable {
    private let observers: [NSObjectProtocol]

    @MainActor
    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        observers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { onChange() }
                } else {
                    Task { @MainActor in onChange() }
                }
            }
        }
    }

    deinit { for observer in observers {
        NotificationCenter.default.removeObserver(observer)
    } }
}

enum EditorReplaceAuthorizationRefusal: Equatable, Sendable {
    case notCurrentSession, authoritySuperseded
    case externalObservationPending, externalChangeAwaitingChoice
    case externalResolutionSuspended, externalResolutionInFlight, liveEditorConvergencePending
    case indeterminateWriteQuarantine, workspaceMutationWriteFence, indeterminateWorkspaceMutation
    case detachedRecoveryAuthority, pendingEditorSource
}

enum EditorReplaceAuthorizationDecision: Equatable, Sendable {
    case allowed
    case refused(EditorReplaceAuthorizationRefusal)
}

enum EditorReplaceAuthorizationCheckpoint: Equatable, Sendable { case validation, commit }

@MainActor
final class EditorReplaceAuthorizationRecord {
    private(set) var checkpoints: [EditorReplaceAuthorizationCheckpoint] = []
    private(set) var refusal: EditorReplaceAuthorizationRefusal?

    func note(_ checkpoint: EditorReplaceAuthorizationCheckpoint, _ decision: EditorReplaceAuthorizationDecision) {
        checkpoints.append(checkpoint)
        if case let .refused(reason) = decision { refusal = reason }
    }
}

struct EditorReplacePlan {
    let stamp: EditorReplaceAuthorityStamp
    let editorStamp: EditorReplaceEditorStamp
    let request: EditorReplaceRequest
    weak var session: DocumentSession?
}

enum EditorReplaceIneligibility: Equatable, Sendable { case findBarHidden, replaceRowCollapsed, noFindSession }
enum EditorReplacePlanFailure: Error, Equatable {
    case ineligible(EditorReplaceIneligibility)
    case noKeyWindowEditor(EditorReplaceDeliveryRefusal)
}

enum EditorReplaceInvocation: Equatable { case menu, barControl }

enum EditorReplaceCommandResult: Equatable {
    case ineligible(EditorReplaceIneligibility)
    case markedText
    case refused(EditorReplaceAuthorizationRefusal)
    case notDelivered(EditorReplaceDeliveryRefusal)
    case delivered(EditorReplaceOutcome)
}

@MainActor
extension AppState {
    var editorReplaceAuthorityGeneration: UInt64 {
        editorFindHost.replaceAuthority.generation
    }

    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
        scheduleStaleEditorReplaceBlockedStatusCheck()
    }

    func advanceEditorReplaceAuthorityGeneration(fileID: StaticString = #fileID, line: UInt = #line) {
        editorFindHost.replaceAuthority.advance(fileID: fileID, line: line)
    }

    func currentEditorReplaceAuthorityStamp(for session: DocumentSession) -> EditorReplaceAuthorityStamp {
        EditorReplaceAuthorityStamp(
            generation: editorReplaceAuthorityGeneration,
            session: ObjectIdentifier(session),
            sourceRevision: session.version
        )
    }

    func noteEditorReplaceFindChromeTransition(
        from old: EditorFindUIState, to new: EditorFindUIState,
        fileID: StaticString = #fileID, line: UInt = #line
    ) {
        if old.queryText != new.queryText || old.matchCase != new.matchCase || old.wholeWord != new.wholeWord {
            editorFindHost.replaceBatch.supersedeIfPreparing()
        }
        if old.isReplaceRowActive, !new.isReplaceRowActive { clearEditorReplaceStatus(fileID: fileID, line: line) }
        guard old.isBarVisible != new.isBarVisible || old.isReplaceExpanded != new.isReplaceExpanded
            || old.focusRequestID != new.focusRequestID || old.focusAppliedID != new.focusAppliedID
            || old.focusSupersededID != new.focusSupersededID
        else { return }
        advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
    }

    func editorReplaceExternalResolutionDidComplete(
        for session: DocumentSession, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
        guard session === shownSession else { return }
        clearEditorReplaceStatus(fileID: fileID, line: line)
        refreshEditorFindCounterFromAppSource()
    }

    @discardableResult
    func refreshEditorFindCounterFromAppSource() -> Bool {
        let controller = editorFindHost.controller
        let revision = UInt64(max(0, shownSession.version))
        guard controller.query != nil,
              controller.documentBinding.identity == activeEditorDocumentIdentity,
              controller.documentBinding.revision != revision
              || !ExactSourceText.matches(controller.documentBinding.text, shownSession.text)
        else { return false }
        ensureEditorFindSessionObserverInstalled()
        controller.documentTextDidChange(text: shownSession.text, revision: revision)
        return true
    }

    // swiftlint:disable:next cyclomatic_complexity
    func editorReplaceAuthorizationDecision(for session: DocumentSession) -> EditorReplaceAuthorizationDecision {
        guard session === shownSession else { return .refused(.notCurrentSession) }
        let id = ObjectIdentifier(session)
        let stateURL = sessionStateURL(for: session)
        if registry.table[session: id].indeterminateWrite != nil { return .refused(.indeterminateWriteQuarantine) }
        if registry.table[session: id].hasIndeterminateMutation { return .refused(.indeterminateWorkspaceMutation) }
        if registry.table[session: id].hasMutationWriteFence { return .refused(.workspaceMutationWriteFence) }
        if let stateURL, registry.table[url: stateURL].isDetached
            || windowState.missingFilePrompt.map({ exactFileURLSpellingMatches($0.fileURL, stateURL) }) == true
        { return .refused(.detachedRecoveryAuthority) }
        if registry.table[session: id]
            .pendingExternalReloadApplication != nil { return .refused(.liveEditorConvergencePending) }
        if registry.table[session: id].externalReloadTask != nil { return .refused(.externalResolutionInFlight) }
        if let stateURL,
           registry.table[url: stateURL]
               .deferredExternalResolution != nil { return .refused(.externalResolutionSuspended) }
        if hasPendingEditorSource(for: session) { return .refused(.pendingEditorSource) }
        if let stateURL,
           registry.table[url: stateURL].pendingExternalText != nil || registry.table[url: stateURL]
               .pendingExternalFileVersion != nil
               || windowState.externalChangePrompt.map({ exactFileURLSpellingMatches($0.fileURL, stateURL) }) == true
        { return .refused(.externalChangeAwaitingChoice) }
        if registry.table[session: id]
            .externalDiskInspectionTask != nil { return .refused(.externalObservationPending) }
        return .allowed
    }

    func editorReplaceAuthorizationDecision(
        for stamp: EditorReplaceAuthorityStamp, session: DocumentSession?
    ) -> EditorReplaceAuthorizationDecision {
        guard let session, session === shownSession else { return .refused(.notCurrentSession) }
        guard stamp == currentEditorReplaceAuthorityStamp(for: session) else { return .refused(.authoritySuperseded) }
        return editorReplaceAuthorizationDecision(for: session)
    }

    func makeEditorReplaceCommitAuthorization(
        stamp: EditorReplaceAuthorityStamp, session: DocumentSession, record: EditorReplaceAuthorizationRecord
    ) -> EditorReplaceAuthorization {
        EditorReplaceAuthorization { [weak self, weak session] in
            MainActor.assumeIsolated {
                guard let self else { record.note(.commit, .refused(.notCurrentSession)); return false }
                self.editorFindHost.replaceAuthority.willCheckCommitForTesting?()
                let decision = self.editorReplaceAuthorizationDecision(for: stamp, session: session)
                record.note(.commit, decision)
                return decision == .allowed
            }
        }
    }

    @discardableResult
    func performEditorReplace(
        replacement: String, invocation: EditorReplaceInvocation = .menu
    ) -> EditorReplaceCommandResult {
        switch makeEditorReplacePlan(replacement: replacement) {
        case let .failure(.ineligible(reason)): .ineligible(reason)
        case let .failure(.noKeyWindowEditor(reason)): .notDelivered(reason)
        case let .success(plan):
            editorReplaceHasMarkedText(for: plan) ? .markedText : deliverEditorReplacePlan(plan, invocation: invocation)
        }
    }

    func editorReplaceHasMarkedText(for plan: EditorReplacePlan) -> Bool {
        EditorReplaceCommandDispatcher.batchEditorHasMarkedText(matching: plan.editorStamp)
            || editorFindHost.replaceMarkedTextOwners.hasMarkedText(in: plan.editorStamp.window)
    }

    func makeEditorReplacePlan(replacement: String) -> Result<EditorReplacePlan, EditorReplacePlanFailure> {
        guard editorFindHost.ui.isBarVisible else { return .failure(.ineligible(.findBarHidden)) }
        guard editorFindHost.ui.isReplaceExpanded else { return .failure(.ineligible(.replaceRowCollapsed)) }
        let controller = editorFindHost.controller
        guard let findSession = controller.session else { return .failure(.ineligible(.noFindSession)) }
        editorFindHost.replaceAuthority.observeKeyWindowChangesIfNeeded()
        switch EditorReplaceCommandDispatcher.captureKeyWindowEditorStamp() {
        case let .failure(reason): return .failure(.noKeyWindowEditor(reason))
        case let .success(editorStamp):
            let session = shownSession
            return .success(EditorReplacePlan(
                stamp: currentEditorReplaceAuthorityStamp(for: session), editorStamp: editorStamp,
                request: EditorReplaceRequest(
                    documentIdentity: controller.documentBinding.identity,
                    sourceRevision: controller.documentBinding.revision,
                    queryGeneration: controller.queryGeneration, session: findSession, replacement: replacement
                ),
                session: session
            ))
        }
    }

    func deliverEditorReplacePlan(
        _ plan: EditorReplacePlan, invocation: EditorReplaceInvocation = .menu
    ) -> EditorReplaceCommandResult {
        let record = EditorReplaceAuthorizationRecord()
        editorFindHost.replaceAuthority.lastAuthorizationRecord = record
        let validation = editorReplaceAuthorizationDecision(for: plan.stamp, session: plan.session)
        record.note(.validation, validation)
        guard case .allowed = validation, let session = plan.session else {
            return .refused(record.refusal ?? .notCurrentSession)
        }
        let command = EditorReplaceCommand(
            request: plan.request,
            authorization: makeEditorReplaceCommitAuthorization(stamp: plan.stamp, session: session, record: record),
            controller: editorFindHost.controller, editorStamp: plan.editorStamp,
            installations: liveEditorDocumentBindingInstallations(for: session)
        )
        var delivery = EditorReplaceCommandDispatcher.send(command)
        if delivery == .notDelivered(.noEditorOnResponderChain),
           invocation == .barControl || isEditorFindCommandContextActive()
        {
            delivery = EditorReplaceCommandDispatcher.sendToKeyWindowEditor(command)
        }
        switch delivery {
        case let .notDelivered(reason): return .notDelivered(reason)
        case .delivered(.refused(.unauthorized)): return .refused(record.refusal ?? .authoritySuperseded)
        case .delivered(.refused(.markedText)): return .markedText
        case let .delivered(outcome):
            switch outcome {
            case .refused(.writerPreflightFailed), .refused(.writeNotApplied), .unverifiedWrite:
                refreshEditorFindCounterFromAppSource()
            default: break
            }
            return .delivered(outcome)
        }
    }
}
