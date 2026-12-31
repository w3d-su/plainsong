import AppKit
import EditorKit
import Foundation
import MarkdownCore

struct EditorReplaceAuthorityStamp: Equatable {
    let generation: UInt64; let session: ObjectIdentifier; let sourceRevision: Int
}

@MainActor final class EditorReplaceAuthorityState {
    private(set) var generation: UInt64 = 0
    var lastAuthorizationRecord: EditorReplaceAuthorizationRecord?, willCheckCommitForTesting: (() -> Void)?
    private struct AdvanceObserver { weak var owner: AnyObject?; let body: (StaticString, UInt) -> Void }
    private var advanceObservers: [ObjectIdentifier: AdvanceObserver] = [:]
    private nonisolated(unsafe) var keyTokens: [NSObjectProtocol] = []
    var advanceObserverCount: Int {
        advanceObservers.count
    }

    deinit { keyTokens.forEach(NotificationCenter.default.removeObserver) }

    func observeAdvances(from owner: AnyObject, body: @escaping (StaticString, UInt) -> Void) {
        advanceObservers = advanceObservers.filter { $0.value.owner != nil }
        advanceObservers[ObjectIdentifier(owner)] = AdvanceObserver(owner: owner, body: body)
    }

    func advance(fileID: StaticString = #fileID, line: UInt = #line) {
        precondition(generation < .max, "Replace authority generation exhausted"); generation += 1
        advanceObservers.values.filter { $0.owner != nil }.forEach { $0.body(fileID, line) }
    }

    func observeKeyWindowChangesIfNeeded() {
        guard keyTokens.isEmpty else { return }
        keyTokens = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread { MainActor.assumeIsolated { self?.advance() } } else {
                    Task { @MainActor in self?.advance() }
                }
            }
        }
    }
}

enum EditorReplaceAuthorizationRefusal: Equatable, Sendable {
    case notCurrentSession, authoritySuperseded, externalObservationPending, externalChangeAwaitingChoice
    case externalResolutionSuspended, externalResolutionInFlight, liveEditorConvergencePending
    case indeterminateWriteQuarantine, workspaceMutationWriteFence, indeterminateWorkspaceMutation
    case detachedRecoveryAuthority, pendingEditorSource
}

enum EditorReplaceAuthorizationDecision: Equatable, Sendable {
    case allowed, refused(EditorReplaceAuthorizationRefusal)
}

enum EditorReplaceAuthorizationCheckpoint: Equatable, Sendable { case validation, commit }

@MainActor final class EditorReplaceAuthorizationRecord {
    private(set) var checkpoints: [EditorReplaceAuthorizationCheckpoint] = []
    private(set) var refusal: EditorReplaceAuthorizationRefusal?
    func note(_ checkpoint: EditorReplaceAuthorizationCheckpoint, _ decision: EditorReplaceAuthorizationDecision) {
        checkpoints.append(checkpoint); if case let .refused(reason) = decision { refusal = reason }
    }
}

struct EditorReplacePlan {
    let stamp: EditorReplaceAuthorityStamp; let editorStamp: EditorReplaceEditorStamp
    let request: EditorReplaceRequest; weak var session: DocumentSession?
}

enum EditorReplaceIneligibility: Equatable, Sendable { case findBarHidden, replaceRowCollapsed, noFindSession }
enum EditorReplacePlanFailure: Error, Equatable {
    case ineligible(EditorReplaceIneligibility), noKeyWindowEditor(EditorReplaceDeliveryRefusal)
}

enum EditorReplaceInvocation: Equatable { case menu, barControl }

enum EditorReplaceCommandResult: Equatable {
    case ineligible(EditorReplaceIneligibility), markedText
    case refused(EditorReplaceAuthorizationRefusal), notDelivered(EditorReplaceDeliveryRefusal)
    case delivered(EditorReplaceOutcome)
}

@MainActor extension AppState {
    var editorReplaceAuthorityGeneration: UInt64 {
        editorFindHost.replaceAuthority.generation
    }

    var editorReplaceActivity: EditorReplaceActivity {
        editorFindHost.replaceBatch.activity
    }

    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
        scheduleStaleEditorReplaceBlockedStatusCheck()
    }

    func advanceEditorReplaceAuthorityGeneration(fileID: StaticString = #fileID, line: UInt = #line) {
        editorFindHost.replaceAuthority.advance(fileID: fileID, line: line)
    }

    func currentEditorReplaceAuthorityStamp(for session: DocumentSession) -> EditorReplaceAuthorityStamp {
        .init(generation: editorReplaceAuthorityGeneration, session: ObjectIdentifier(session),
              sourceRevision: session.version)
    }

    func editorReplaceExternalResolutionDidComplete(
        for session: DocumentSession, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        advanceEditorReplaceAuthorityGeneration(fileID: fileID, line: line)
        guard session === shownSession else { return }
        clearEditorReplaceStatus(fileID: fileID, line: line); refreshEditorFindCounterFromAppSource()
    }

    @discardableResult func refreshEditorFindCounterFromAppSource() -> Bool {
        let ctrl = editorFindHost.controller, rev = UInt64(max(0, shownSession.version))
        guard ctrl.query != nil, ctrl.documentBinding.identity == activeEditorDocumentIdentity,
              ctrl.documentBinding.revision != rev
              || !ExactSourceText.matches(ctrl.documentBinding.text, shownSession.text) else { return false }
        ensureEditorFindSessionObserverInstalled()
        ctrl.documentTextDidChange(text: shownSession.text, revision: rev); return true
    }

    func editorReplaceAuthorizationDecision(for session: DocumentSession) -> EditorReplaceAuthorizationDecision {
        guard session === shownSession else { return .refused(.notCurrentSession) }
        let rec = registry[session], stateURL = sessionStateURL(for: session), urlRec = stateURL.map { registry[$0] }
        if rec.indeterminateWrite != nil { return .refused(.indeterminateWriteQuarantine) }
        if rec.hasIndeterminateMutation { return .refused(.indeterminateWorkspaceMutation) }
        if rec.hasMutationWriteFence { return .refused(.workspaceMutationWriteFence) }
        if let stateURL, urlRec?.isDetached == true
            || windowState.missingFilePrompt?.fileURL.matchesPath(stateURL) == true
        { return .refused(.detachedRecoveryAuthority) }
        if rec.pendingExternalReloadApplication != nil { return .refused(.liveEditorConvergencePending) }
        if rec.externalReloadTask != nil { return .refused(.externalResolutionInFlight) }
        if urlRec?.deferredExternalResolution != nil { return .refused(.externalResolutionSuspended) }
        if hasPendingEditorSource(for: session) { return .refused(.pendingEditorSource) }
        if let stateURL, urlRec?.hasExternalConflict == true
            || windowState.externalChangePrompt?.fileURL.matchesPath(stateURL) == true
        { return .refused(.externalChangeAwaitingChoice) }
        return rec.externalDiskInspectionTask != nil ? .refused(.externalObservationPending) : .allowed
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
                let dec = self.editorReplaceAuthorizationDecision(for: stamp, session: session)
                record.note(.commit, dec); return dec == .allowed
            }
        }
    }

    @discardableResult func performEditorReplace(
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
        let host = editorFindHost, ctrl = host.controller
        guard host.ui.isBarVisible else { return .failure(.ineligible(.findBarHidden)) }
        guard host.ui.isReplaceExpanded else { return .failure(.ineligible(.replaceRowCollapsed)) }
        guard let findSession = ctrl.session else { return .failure(.ineligible(.noFindSession)) }
        host.replaceAuthority.observeKeyWindowChangesIfNeeded()
        switch EditorReplaceCommandDispatcher.captureKeyWindowEditorStamp() {
        case let .failure(reason): return .failure(.noKeyWindowEditor(reason))
        case let .success(editorStamp):
            let session = shownSession
            return .success(.init(
                stamp: currentEditorReplaceAuthorityStamp(for: session), editorStamp: editorStamp,
                request: .init(documentIdentity: ctrl.documentBinding.identity,
                               sourceRevision: ctrl.documentBinding.revision, queryGeneration: ctrl.queryGeneration,
                               session: findSession, replacement: replacement),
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
        { delivery = EditorReplaceCommandDispatcher.sendToKeyWindowEditor(command) }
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

    func installEditorReplacePresentationIfNeeded() {
        guard !editorFindHost.didInstallReplacePresentation else { return }
        editorFindHost.didInstallReplacePresentation = true
        editorFindHost.replaceBatch.onPresentationChange = { [weak self] in
            guard let self, !editorFindHost.isReplacePresentationPublishPending else { return }
            editorFindHost.isReplacePresentationPublishPending = true
            Task { @MainActor [weak self] in
                guard let self else { return }; let host = editorFindHost
                host.isReplacePresentationPublishPending = false; objectWillChange.send()
                guard case .preparing = editorReplaceActivity
                else { host.didAnnounceReplacePreparation = false; return }
                if !host.didAnnounceReplacePreparation,
                   let text = EditorReplaceStatusText.progress(editorReplaceActivity)
                { host.didAnnounceReplacePreparation = true; announceEditorReplaceStatus(text) }
            }
        }
    }

    func setEditorReplaceExpanded(_ expanded: Bool) {
        guard editorFindHost.ui.isReplaceExpanded != expanded else { return }
        installEditorReplacePresentationIfNeeded(); mutateEditorFindUI { $0.isReplaceExpanded = expanded }
    }

    func handleEditorReplaceTextChange(_ text: String) {
        guard !ExactSourceText.matches(editorFindHost.ui.replacementText, text) else { return }
        let prev = editorFindHost.ui.replacementValidity, validity = EditorReplacePlanning.validateReplacement(text)
        mutateEditorFindUI { $0.replacementText = text; $0.replacementValidity = validity }
        setEditorReplaceReplacement(text); clearEditorReplaceStatus()
        if validity != prev, let err = EditorReplaceStatusText.fieldError(validity) { announceEditorReplaceStatus(err) }
    }

    @discardableResult func clearEditorReplaceStatus(fileID: StaticString = #fileID, line: UInt = #line) -> UInt64 {
        let host = editorFindHost, next = host.replaceStatusSerial &+ 1
        host.traceReplaceBarAction("clearReplaceStatus serial->\(next)", fileID: fileID, line: line)
        host.replaceStatusSerial = next
        if host.replaceStatus != nil { host.replaceStatus = nil; objectWillChange.send() }
        return next
    }

    func showOrRefocusEditorFindAndReplace() {
        guard hasOpenDocument, isEditorFindCommandContextActive() else { return }
        setEditorReplaceExpanded(true); showOrRefocusEditorFind()
    }

    func isEditorReplaceMenuCommandEligible() -> Bool {
        hasOpenDocument && editorFindHost.ui.isReplaceRowActive
            && editorFindHost.ui.replacementValidity == .valid && isEditorFindCommandContextActive()
    }

    @discardableResult func performEditorReplaceMenuCommand() -> EditorReplaceCommandResult? {
        isEditorReplaceMenuCommandEligible() ? runEditorReplace(invocation: .menu) : nil
    }

    @discardableResult func performEditorReplaceAllMenuCommand() -> Bool {
        isEditorReplaceMenuCommandEligible() ? startEditorReplaceAll(invocation: .menu) : false
    }

    @discardableResult func replaceFromEditorReplaceBar(in window: NSWindow?) -> EditorReplaceCommandResult? {
        isEditorReplaceBarActionAllowed(from: window) ? runEditorReplace(invocation: .barControl) : nil
    }

    @discardableResult func replaceAllFromEditorReplaceBar(in window: NSWindow?) -> Bool {
        isEditorReplaceBarActionAllowed(from: window) ? startEditorReplaceAll(invocation: .barControl) : false
    }

    private func isEditorReplaceBarActionAllowed(from window: NSWindow?) -> Bool {
        let ui = editorFindHost.ui
        let ok = hasOpenDocument && ui.isReplaceRowActive && ui.replacementValidity == .valid
            && window != nil && window === editorFindKeyWindow()
        editorFindHost.traceReplaceBarAction("barAction ok=\(ok) window=\(window?.windowNumber ?? -1)"); return ok
    }

    private func runEditorReplace(invocation: EditorReplaceInvocation) -> EditorReplaceCommandResult {
        installEditorReplacePresentationIfNeeded(); let serial = clearEditorReplaceStatus()
        let result = performEditorReplace(replacement: editorFindHost.ui.replacementText, invocation: invocation)
        publishEditorReplaceStatus(EditorReplaceStatusText.status(for: result), serial: serial); return result
    }

    private func startEditorReplaceAll(invocation: EditorReplaceInvocation) -> Bool {
        let host = editorFindHost; installEditorReplacePresentationIfNeeded()
        let serial = clearEditorReplaceStatus(), replacement = host.ui.replacementText
        host.traceReplaceBarAction("startReplaceAll invocation=\(invocation) serial=\(serial)")
        host.replaceAllTask?.cancel()
        host.replaceAllTask = Task { @MainActor [weak self] in
            guard let self, editorFindHost.replaceStatusSerial == serial, editorFindHost.ui.isReplaceRowActive
            else { return }
            let result = await performEditorReplaceAll(replacement: replacement, invocation: invocation)
            publishEditorReplaceStatus(EditorReplaceStatusText.status(for: result), serial: serial)
        }
        return true
    }

    private func publishEditorReplaceStatus(_ status: EditorReplaceStatus?, serial: UInt64) {
        let host = editorFindHost; guard serial == host.replaceStatusSerial, host.ui.isReplaceRowActive else { return }
        host.replaceStatus = status; objectWillChange.send(); if let status { announceEditorReplaceStatus(status.text) }
    }

    func announceEditorReplaceStatus(_ text: String) {
        editorFindHost.lastReplaceAnnouncement = text
        NSAccessibility.post(
            element: NSApp.keyWindow.map { $0 as Any } ?? NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }
}
