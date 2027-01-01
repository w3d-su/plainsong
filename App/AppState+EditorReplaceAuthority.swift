import AppKit
import EditorKit
import Foundation
import MarkdownCore

/// What a Replace plan captured about App authority when it was made.
///
/// `generation` is App's monotonic replacement-authority generation; the session and its
/// monotonic `DocumentSession.version` make an edit supersede the plan without adding work
/// to the keystroke path. The editor-side half (key window, installation, applied
/// selection) is `EditorReplaceEditorStamp`, compared by EditorKit at delivery.
struct EditorReplaceAuthorityStamp: Equatable {
    let generation: UInt64
    let session: ObjectIdentifier
    let sourceRevision: Int
}

/// App-owned monotonic replacement-authority generation (`docs/editor-replace-gates.md`
/// §5.7 rule 7). It only ever advances; a plan whose captured generation differs at commit
/// fails before any undo group opens, even if every observable value has since returned.
@MainActor
final class EditorReplaceAuthorityState {
    private(set) var generation: UInt64 = 0
    /// Authorization record of the most recent command, for diagnostics and tests.
    var lastAuthorizationRecord: EditorReplaceAuthorizationRecord?
    /// Test seam: runs inside EditorKit's commit-time authorization call, before App
    /// evaluates it, so a test can make a fence appear between validation and commit.
    var willCheckCommitForTesting: (() -> Void)?
    var onAdvance: ((_ fileID: StaticString, _ line: UInt) -> Void)?

    private struct AdvanceObserver {
        weak var owner: AnyObject?
        let body: (StaticString, UInt) -> Void
    }

    private var advanceObservers: [ObjectIdentifier: AdvanceObserver] = [:]
    var advanceObserverCount: Int {
        advanceObservers.count
    }

    private var keyWindowObservation: EditorReplaceKeyWindowObservation?

    /// The window and document of the plan captured last.
    private struct CapturedPlan {
        let generation: UInt64
        weak var host: EditorFindHost?
        weak var session: DocumentSession?
    }

    private var capturedPlan: CapturedPlan?

    func observeAdvances(from owner: AnyObject, body: @escaping (StaticString, UInt) -> Void) {
        // A closed window's host never unregisters; drop it here.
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

    /// Call before stamping a plan. At most one window owns a plan at the current generation:
    /// the key-window change between two presses advances it, and so does this if none came.
    func willCapturePlan(in host: EditorFindHost, for session: DocumentSession) {
        if let capturedPlan, capturedPlan.generation == generation, capturedPlan.host !== host {
            advance()
        }
        capturedPlan = CapturedPlan(generation: generation, host: host, session: session)
    }

    /// For an event about one window or document. All windows share the generation, so when
    /// the current plan is not concerned, an advance could only drop another window's press.
    func advance(
        fileID: StaticString, line: UInt, concerning concerns: (EditorFindHost, DocumentSession) -> Bool
    ) {
        if let capturedPlan, capturedPlan.generation == generation,
           let host = capturedPlan.host, let session = capturedPlan.session, !concerns(host, session)
        {
            return
        }
        advance(fileID: fileID, line: line)
    }

    /// Key-window changes supersede every outstanding plan. Installed with the first plan:
    /// a plan can only be superseded by changes after its capture.
    func observeKeyWindowChangesIfNeeded() {
        guard keyWindowObservation == nil else { return }
        keyWindowObservation = EditorReplaceKeyWindowObservation { [weak self] in self?.advance() }
    }
}

/// Owns the key-window notification observers and removes them when released.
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

@MainActor
extension AppState {
    var editorReplaceAuthorityGeneration: UInt64 {
        editorFindHost.replaceAuthority.generation
    }

    /// Called from `didSet` on this window's document, prompts and editor focus request. The
    /// registry's fences and editor installations have their own hook
    /// (`installSharedRegistryHook`). Any of them set **or cleared** advances the generation,
    /// unless a plan is current and neither its window nor its document is concerned.
    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
        scheduleStaleEditorReplaceBlockedStatusCheck()
    }

    /// Rebind, reload, rekey, focus, and bar transitions call this directly. They supersede
    /// this window's plan, and any window's plan for `session` (by default the one shown here).
    func advanceEditorReplaceAuthorityGeneration(
        for session: DocumentSession? = nil, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        let session = session ?? shownSession
        editorFindHost.replaceAuthority.advance(fileID: fileID, line: line) { host, planned in
            host === editorFindHost || planned === session
        }
    }

    /// Both selection observers of a Replace All call this; `false` means nothing changed.
    /// STTextView can repeat its notification, for example while the bar action hands focus
    /// back through AppKit. That is harmless while the complete editor stamp is unchanged.
    /// Once the shared generation has moved, `plan` is already superseded, and another advance
    /// could only drop a newer press.
    @discardableResult
    func supersedeEditorReplacePlanIfEditorChanged(
        _ plan: EditorReplacePlan, fileID: StaticString = #fileID, line: UInt = #line
    ) -> Bool {
        guard EditorReplaceCommandDispatcher.captureKeyWindowEditorStamp() != .success(plan.editorStamp)
        else { return false }
        if plan.stamp.generation == editorReplaceAuthorityGeneration {
            advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
        }
        return true
    }

    func currentEditorReplaceAuthorityStamp(for session: DocumentSession) -> EditorReplaceAuthorityStamp {
        EditorReplaceAuthorityStamp(
            generation: editorReplaceAuthorityGeneration,
            session: ObjectIdentifier(session),
            sourceRevision: session.version
        )
    }

    /// Bar open/close, replacement-row expand/collapse (PR H's collapse seam), and every
    /// find-focus token transition (⌘F request, key-window receipt, ⇧⌘F supersession)
    /// supersede outstanding plans. Counter and query updates do not advance the generation:
    /// the query generation and source revision already fence those. A query or option change
    /// still stops a *preparing* Replace All at once instead of letting it drain to a refusal.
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

    /// Reload or Keep Mine finished converging every live installation (§5.6 last rows).
    ///
    /// No earlier plan for `session`, or of this window, can commit: the generation advances
    /// past it. Find is then revalidated against the accepted source and recomputes
    /// **counter-only** when its binding does not already describe that exact source and
    /// revision. Nothing is queued; the user makes a fresh explicit Replace against the
    /// recomputed session.
    func editorReplaceExternalResolutionDidComplete(
        for session: DocumentSession, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        advanceEditorReplaceAuthorityGeneration(for: session, fileID: fileID, line: line)
        guard session === shownSession else { return }
        clearEditorReplaceStatus(fileID: fileID, line: line)
        refreshEditorFindCounterFromAppSource()
    }

    /// Counter-only Find recompute from App's current source, when Find is bound to this
    /// document but holds a different source or revision. Never navigates and never rebinds.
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

    /// The closure EditorKit calls at commit, immediately before writer preflight and in
    /// the same synchronous turn as the native insert. It is bound to the exact session
    /// and stamp the plan captured, and answers from live App state, never a cached bit.
    func makeEditorReplaceCommitAuthorization(
        stamp: EditorReplaceAuthorityStamp, session: DocumentSession, record: EditorReplaceAuthorizationRecord
    ) -> EditorReplaceAuthorization {
        EditorReplaceAuthorization { [weak self, weak session] in
            MainActor.assumeIsolated {
                guard let self else {
                    record.note(.commit, .refused(.notCurrentSession))
                    return false
                }
                self.editorFindHost.replaceAuthority.willCheckCommitForTesting?()
                let decision = self.editorReplaceAuthorizationDecision(for: stamp, session: session)
                record.note(.commit, decision)
                return decision == .allowed
            }
        }
    }

    /// One explicit Replace of the current match: plan, then deliver in the same turn.
    ///
    /// The bar's Replace button, Return in the replacement field, and Edit ▸ Replace all
    /// call this. Composition in any of the three marked-text owners refuses first.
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

    /// §5.5: the installed editor, the owned query field, or the owned replacement field.
    /// Read live at the command boundary only; nothing observes composition per keystroke.
    func editorReplaceHasMarkedText(for plan: EditorReplacePlan) -> Bool {
        EditorReplaceCommandDispatcher.batchEditorHasMarkedText(matching: plan.editorStamp)
            || editorFindHost.replaceMarkedTextOwners.hasMarkedText(in: plan.editorStamp.window)
    }

    /// Captures the App authority stamp, the key-window editor stamp, and the exact Find
    /// request. Performs no authorization, navigation, or mutation.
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
            editorFindHost.replaceAuthority.willCapturePlan(in: editorFindHost, for: session)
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

    /// Validates the plan's authority, then routes it to the key window's installed editor:
    /// the responder chain first, and App's find-chrome fallback exactly where Find uses it.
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
