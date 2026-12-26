import AppKit
import EditorKit
import Foundation
import MarkdownCore

/// Replacement-row intents (`docs/editor-replace-gates.md` §5.1, R8): disclosure, the owned
/// field's value, Edit ▸ Find and Replace… / Replace / Replace All, and the bar's own Replace,
/// Replace All and Cancel. The batch path owns validation, preparation and commit.
@MainActor
extension AppState {
    var editorReplaceActivity: EditorReplaceActivity {
        editorFindHost.replaceBatch.activity
    }

    /// The session is nil while matches recompute — including the recount inside a
    /// committed Replace — so a session-derived flag would flap disabled and force a
    /// focused row button to resign first responder mid-action. The committed query is
    /// stable across recomputes, matching menu eligibility (`isReplaceRowActive` never
    /// consults session state either). The row's Replace / Replace All and the Cancel
    /// focus hand-off both read this, so they cannot disagree.
    var editorReplaceHasQuery: Bool {
        editorFindHost.controller.query.map { !$0.pattern.isEmpty } ?? false
    }

    /// Replace All progress reaches SwiftUI through `objectWillChange`, coalesced onto the next
    /// main turn: the runtime can change inside a representable update (an owner mount
    /// advances the authority generation), and publishing there is undefined.
    func installEditorReplacePresentationIfNeeded() {
        guard !editorFindHost.didInstallReplacePresentation else { return }
        editorFindHost.didInstallReplacePresentation = true
        editorFindHost.replaceBatch.onPresentationChange = { [weak self] in
            self?.scheduleEditorReplacePresentationPublish()
        }
    }

    private func scheduleEditorReplacePresentationPublish() {
        guard !editorFindHost.isReplacePresentationPublishPending else { return }
        editorFindHost.isReplacePresentationPublishPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            editorFindHost.isReplacePresentationPublishPending = false
            objectWillChange.send()
            announceEditorReplacePreparationIfStarted()
        }
    }

    /// Progress is a visible label VoiceOver can read at any time; its start is also spoken
    /// once per plan, without speaking each of up to 100 progress updates.
    private func announceEditorReplacePreparationIfStarted() {
        let activity = editorReplaceActivity
        guard case .preparing = activity else {
            editorFindHost.didAnnounceReplacePreparation = false
            return
        }
        guard !editorFindHost.didAnnounceReplacePreparation,
              let text = EditorReplaceStatusText.progress(activity)
        else { return }
        editorFindHost.didAnnounceReplacePreparation = true
        announceEditorReplaceStatus(text)
    }

    // MARK: - Row state

    /// Disclosure. Collapsing is a find-chrome transition: it advances the Replace authority
    /// generation (the collapse seam PR G left), so a preparing plan stops and Edit ▸ Replace
    /// / Replace All become ineligible while the retained value stays in the field.
    func setEditorReplaceExpanded(_ expanded: Bool) {
        guard editorFindHost.ui.isReplaceExpanded != expanded else { return }
        installEditorReplacePresentationIfNeeded()
        var ui = editorFindHost.ui
        ui.isReplaceExpanded = expanded
        setEditorFindUI(ui)
    }

    func toggleEditorReplaceExpanded() {
        setEditorReplaceExpanded(!editorFindHost.ui.isReplaceExpanded)
    }

    /// The replacement field's committed value (never called while it holds marked text).
    /// Runs on replacement-field edits only; editor keystrokes never reach it.
    func handleEditorReplaceTextChange(_ text: String) {
        guard !ExactSourceText.matches(editorFindHost.ui.replacementText, text) else { return }
        var ui = editorFindHost.ui
        ui.replacementText = text
        ui.replacementValidity = EditorReplacePlanning.validateReplacement(text)
        let previousValidity = editorFindHost.ui.replacementValidity
        setEditorFindUI(ui)
        setEditorReplaceReplacement(text)
        clearEditorReplaceStatus()
        // The error is also the field's accessibility help; speak it when it first appears.
        if ui.replacementValidity != previousValidity,
           let error = EditorReplaceStatusText.fieldError(ui.replacementValidity)
        {
            announceEditorReplaceStatus(error)
        }
    }

    /// Lifecycle resets and value edits drop the row's last message. The serial also makes a
    /// Replace All that finishes afterwards unable to write its stale result.
    func clearEditorReplaceStatus(fileID: StaticString = #fileID, line: UInt = #line) {
        editorFindHost.traceReplaceBarAction(
            "clearReplaceStatus serial \(editorFindHost.replaceStatusSerial)"
                + "->\(editorFindHost.replaceStatusSerial &+ 1)",
            fileID: fileID,
            line: line
        )
        editorFindHost.replaceStatusSerial &+= 1
        guard editorFindHost.replaceStatus != nil else { return }
        editorFindHost.replaceStatus = nil
        objectWillChange.send()
    }

    // MARK: - Menu commands

    /// Edit ▸ Find and Replace…: ⌘F's eligibility, then expand and show/re-focus the query
    /// with select-all through the **existing** query-focus receipt. Tab or a click reaches
    /// the replacement field; it has no focus token of its own to compete with the query's.
    func showOrRefocusEditorFindAndReplace() {
        guard hasOpenDocument, isEditorFindCommandContextActive() else { return }
        setEditorReplaceExpanded(true)
        showOrRefocusEditorFind()
    }

    /// Edit ▸ Replace / Replace All: Find's key-window responder eligibility (the editor,
    /// either owned field editor, or reported first-row chrome) **and** a visible bar with an
    /// expanded row and a valid value. Delivery then reaches only the key window's editor.
    func isEditorReplaceMenuCommandEligible() -> Bool {
        hasOpenDocument
            && editorFindHost.ui.isReplaceRowActive
            && editorFindHost.ui.replacementValidity == .valid
            && isEditorFindCommandContextActive()
    }

    @discardableResult
    func performEditorReplaceMenuCommand() -> EditorReplaceCommandResult? {
        guard isEditorReplaceMenuCommandEligible() else { return nil }
        return runEditorReplace(invocation: .menu)
    }

    @discardableResult
    func performEditorReplaceAllMenuCommand() -> Bool {
        guard isEditorReplaceMenuCommandEligible() else { return false }
        return startEditorReplaceAll(invocation: .menu)
    }

    // MARK: - Bar controls

    /// The Replace button and Return in the replacement field, from the bar in `window`.
    /// Like Next / Previous, the bar's own controls skip the menu's responder-context guard,
    /// but they still require the row, a valid value, and that `window` is the key window:
    /// `AppState` is shared, so a press in a background window's bar (VoiceOver can press it
    /// without making it key) must never reach the key window's editor.
    @discardableResult
    func replaceFromEditorReplaceBar(in window: NSWindow?) -> EditorReplaceCommandResult? {
        editorFindHost.traceReplaceBarAction(
            "barReplaceInvoked window=\(window?.windowNumber ?? -1)"
        )
        guard isEditorReplaceBarActionAllowed(from: window) else { return nil }
        return runEditorReplace(invocation: .barControl)
    }

    @discardableResult
    func replaceAllFromEditorReplaceBar(in window: NSWindow?) -> Bool {
        editorFindHost.traceReplaceBarAction(
            "barReplaceAllInvoked window=\(window?.windowNumber ?? -1)"
        )
        guard isEditorReplaceBarActionAllowed(from: window) else { return false }
        return startEditorReplaceAll(invocation: .barControl)
    }

    private func isEditorReplaceBarActionAllowed(from window: NSWindow?) -> Bool {
        guard hasOpenDocument, editorFindHost.ui.isReplaceRowActive,
              editorFindHost.ui.replacementValidity == .valid,
              let window, let keyWindow = editorFindKeyWindow()
        else {
            editorFindHost.traceReplaceBarAction(
                "barActionDenied clause=\(editorReplaceBarActionDenial(from: window))"
            )
            return false
        }
        guard window === keyWindow else {
            editorFindHost.traceReplaceBarAction(
                "barActionDenied clause=windowNotKey window=\(window.windowNumber) "
                    + "key=\(keyWindow.windowNumber) appKey=\(NSApp.keyWindow?.windowNumber ?? -1)"
            )
            return false
        }
        editorFindHost.traceReplaceBarAction("barActionAllowed window=\(window.windowNumber)")
        return true
    }

    /// Names the first failing clause of `isEditorReplaceBarActionAllowed`'s guard, for the
    /// DEBUG press trace. `windowNotKey` is reported by the caller's identity check instead.
    private func editorReplaceBarActionDenial(from window: NSWindow?) -> String {
        guard hasOpenDocument else { return "hasOpenDocument" }
        guard editorFindHost.ui.isReplaceRowActive else { return "isReplaceRowActive" }
        guard editorFindHost.ui.replacementValidity == .valid else {
            return "replacementValidity=\(editorFindHost.ui.replacementValidity)"
        }
        guard window != nil else { return "windowNil" }
        guard editorFindKeyWindow() != nil else {
            return "keyWindowNil window=\(window?.windowNumber ?? -1)"
        }
        return "windowNotKey"
    }

    /// Explicit Cancel while preparing; a distinct `.cancelled` result (PR G review fix 6).
    func cancelEditorReplaceAllFromBar() {
        guard editorFindHost.replaceBatch.isPreparing else { return }
        cancelEditorReplaceAll()
    }

    // MARK: - Internals

    private func runEditorReplace(invocation: EditorReplaceInvocation) -> EditorReplaceCommandResult {
        installEditorReplacePresentationIfNeeded()
        let serial = advanceEditorReplaceStatusSerial()
        let result = performEditorReplace(
            replacement: editorFindHost.ui.replacementText,
            invocation: invocation
        )
        publishEditorReplaceStatus(EditorReplaceStatusText.status(for: result), serial: serial)
        return result
    }

    /// A press must never wait out a write fence, composition or a missing Find session.
    /// Capture the command now. Only the still-current command may start preparation.
    private func startEditorReplaceAll(invocation: EditorReplaceInvocation) -> Bool {
        installEditorReplacePresentationIfNeeded()
        let serial = advanceEditorReplaceStatusSerial()
        let replacement = editorFindHost.ui.replacementText
        editorFindHost.traceReplaceBarAction(
            "startReplaceAll invocation=\(invocation) serial=\(serial)"
        )
        let start: EditorReplaceBatchCapture
        switch planEditorReplaceAll(replacement: replacement, invocation: invocation) {
        case let .refused(result):
            editorFindHost.traceReplaceBarAction("replaceAllReturn \(result.replaceBatchTraceSummary)")
            editorFindHost.replaceAllTask = nil
            publishEditorReplaceStatus(EditorReplaceStatusText.status(for: result), serial: serial)
            return true
        case let .ready(value): start = value
        }

        // A selection can move away and back before preparation installs its observer.
        let observation = EditorReplaceCommandDispatcher.observeBatchSelectionChanges { [weak self] in
            guard let self, editorFindHost.replaceStatusSerial == serial else { return }
            // STTextView can emit a duplicate selection notification while the bar action
            // hands focus back through AppKit. It is harmless when the complete editor stamp
            // is unchanged. Only a real stamp change invalidates this captured command.
            guard EditorReplaceCommandDispatcher.captureKeyWindowEditorStamp() != .success(start.plan.editorStamp)
            else { return }
            advanceEditorReplaceAuthorityGeneration()
        }
        guard let observation else { return false }
        editorFindHost.replaceAllTask = Task { @MainActor [weak self] in
            observation.stop()
            guard let self, !Task.isCancelled else { return }
            let guardHolds = editorFindHost.replaceStatusSerial == serial && canStartEditorReplaceAll(start)
            editorFindHost.traceReplaceBarAction(
                "replaceAllTaskFirstRun holds=\(guardHolds) expectedSerial=\(serial) "
                    + "actualSerial=\(editorFindHost.replaceStatusSerial) "
                    + "rowActive=\(editorFindHost.ui.isReplaceRowActive)"
            )
            guard guardHolds, let result = await performEditorReplaceAllIfCurrent(start) else { return }
            publishEditorReplaceStatus(EditorReplaceStatusText.status(for: result), serial: serial)
        }
        return true
    }

    private func canStartEditorReplaceAll(_ start: EditorReplaceBatchCapture) -> Bool {
        let ui = editorFindHost.ui
        let request = start.plan.request
        guard hasOpenDocument, ui.isReplaceRowActive, ui.replacementValidity == .valid,
              let window = editorFindKeyWindow(), ObjectIdentifier(window) == start.plan.editorStamp.window,
              ui.makeSearchQuery() == request.session.query,
              ExactSourceText.matches(ui.queryText, request.session.query.pattern),
              ExactSourceText.matches(ui.replacementText, request.replacement)
        else { return false }
        return start.invocation == .barControl || isEditorFindCommandContextActive()
    }

    private func advanceEditorReplaceStatusSerial(
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> UInt64 {
        editorFindHost.replaceStatusSerial &+= 1
        editorFindHost.traceReplaceBarAction(
            "statusSerial=\(editorFindHost.replaceStatusSerial)",
            fileID: fileID,
            line: line
        )
        if editorFindHost.replaceStatus != nil {
            editorFindHost.replaceStatus = nil
            objectWillChange.send()
        }
        return editorFindHost.replaceStatusSerial
    }

    private func publishEditorReplaceStatus(_ status: EditorReplaceStatus?, serial: UInt64) {
        guard serial == editorFindHost.replaceStatusSerial, editorFindHost.ui.isReplaceRowActive else {
            editorFindHost.traceReplaceBarAction(
                "publishStatusDrop serial=\(serial) actual=\(editorFindHost.replaceStatusSerial) "
                    + "rowActive=\(editorFindHost.ui.isReplaceRowActive) "
                    + "status=\(String(describing: status))"
            )
            return
        }
        editorFindHost.replaceStatus = status
        objectWillChange.send()
        if let status {
            announceEditorReplaceStatus(status.text)
        }
    }

    /// Spoken, not only shown: VoiceOver hears results, refusals, blocked and overflow states.
    func announceEditorReplaceStatus(_ text: String) {
        editorFindHost.lastReplaceAnnouncement = text
        let element: Any = NSApp.keyWindow.map { $0 as Any } ?? NSApp as Any
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }
}
