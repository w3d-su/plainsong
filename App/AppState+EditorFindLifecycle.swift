import AppKit
import EditorKit
import Foundation
import MarkdownCore

@MainActor
extension AppState {
    // MARK: - Lifecycle

    /// `fromEditor`: the editor published this text, so it already shows it. Text from elsewhere
    /// (Reload, the Inspector) reaches the editor on the next window update, and a key typed before
    /// that is dropped, so that text always publishes the cancel.
    func notifyEditorFindDocumentDidChange(fromEditor: Bool = false) {
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        if fromEditor {
            cancelPendingFindNavigationIfNeeded()
        } else {
            cancelPublishedFindNavigationOnSharedChannel()
        }
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity, text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
        if editorFindHost.controller.documentBinding.identity != binding.identity {
            editorFindHost.controller.rebindDocument(binding)
        } else {
            editorFindHost.controller.documentTextDidChange(text: binding.text, revision: binding.revision)
        }
    }

    /// Text/revision changed for the same session identity without going through
    /// `applyDocumentText` (External Reload, Keep Mine, clean auto-adoption).
    func notifyEditorFindExternalContentDidReplace() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        notifyEditorFindDocumentDidChange()
    }

    func notifyEditorFindExternalContentDidReplace(inWindowsShowing session: DocumentSession) {
        for facade in allFacadesIncludingSelf() where facade.shownSession === session {
            facade.notifyEditorFindExternalContentDidReplace()
        }
    }

    /// URL / retained identity rekey (rename, move, Save Copy adoption) without a full
    /// document switch — rebind so Find identity tracks the new URL.
    func notifyEditorFindDocumentIdentityDidRekey() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.latestKnownEditorSelection = nil
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        editorFindHost.controller.rebindDocument(EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity, text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        ))
    }

    /// A rekey of a shared session reaches every window showing it: each façade has its own
    /// Find host, and a sibling left bound to the old identity would keep searching and
    /// replacing under a document that no longer owns the session's state.
    func notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing session: DocumentSession) {
        for facade in allFacadesIncludingSelf() where facade.shownSession === session {
            facade.notifyEditorFindDocumentIdentityDidRekey()
        }
    }

    /// Workspace search is about to take the editor selection for `selection`.
    ///
    /// `commitWorkspaceSearchActivation` skips `setCurrentDocument` when the result is
    /// already the current document, so nothing else fences find there. Without this, a find
    /// match that started computing *before* the activation lands afterwards, draws a higher
    /// navigation ID from the shared generation, and drags the selection back to the find
    /// hit. Must run before the search navigation is issued so its cancel carries the older ID.
    func notifyEditorFindWorkspaceSearchWillNavigate(to selection: NSRange) {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        editorFindHost.latestKnownEditorSelection = nil
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        syncEditorFindControllerDocument()
        yieldEditorFindNavigation(caretAnchorUTF16: selection.location)
    }

    /// Gives up find's claim on the editor selection without losing the query.
    ///
    /// Re-runs the retained query as a counter-only (`.patternOnly`) generation: that cancels
    /// in-flight work, drops any unpublished navigation and pending step intent, cancels one still
    /// on the shared channel through `onSessionDidChange`, and still refreshes the counter. The
    /// first later ⌘G activates the match at the new anchor instead of stepping past it.
    func yieldEditorFindNavigation(caretAnchorUTF16 anchor: Int?) {
        guard let query = editorFindHost.controller.query, !query.pattern.isEmpty else {
            editorFindHost.controller.cancelInFlightWork()
            cancelPublishedFindNavigationOnSharedChannel()
            return
        }
        if let anchor { editorFindHost.controller.setCaretAnchor(anchor) }
        editorFindHost.controller.setQuery(query, emitsNavigation: false)
    }

    func notifyEditorFindDocumentDidSwitch() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        editorFindHost.latestKnownEditorSelection = nil
        cancelPublishedFindNavigationOnSharedChannel()
        guard hasOpenDocument else {
            editorFindHost.controller.clearForNoDocument()
            var ui = editorFindHost.ui
            ui.closeBar()
            ui.isReplaceExpanded = false
            ui.applySessionPresentation(nil)
            setEditorFindUI(ui)
            clearEditorFindChromeFocus()
            return
        }
        ensureEditorFindSessionObserverInstalled()
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity, text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
        if editorFindHost.ui.isBarVisible {
            var ui = editorFindHost.ui
            ui.resetChromeKeepingQuery()
            setEditorFindUI(ui)
            editorFindHost.controller.rebindDocument(binding)
        } else if editorFindHost.controller.query != nil {
            editorFindHost.controller.rebindDocument(binding)
        }
    }

    func notifyEditorFindWorkspaceDidClose() {
        advanceEditorReplaceAuthorityGeneration()
        cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.controller.clearForNoDocument()
        editorFindHost.latestKnownEditorSelection = nil
        var ui = editorFindHost.ui
        ui.closeBar()
        ui.queryText = ""
        ui.isReplaceExpanded = false
        ui.replacementText = ""
        ui.replacementValidity = .valid
        ui.applySessionPresentation(nil)
        setEditorFindUI(ui)
        setEditorReplaceReplacement("")
        clearEditorReplaceStatus()
        clearEditorFindChromeFocus()
    }

    // MARK: - Selection & Chrome Focus

    func refreshEditorFindCaretFromResponderIfPossible() {
        if let range = appliedEditorSelectionUTF16() {
            editorFindHost.controller.setCaretAnchor(range.location)
        } else if let known = usableCachedEditorSelection() {
            editorFindHost.controller.setCaretAnchor(known.location)
        }
    }

    /// The cached selection, but only while it still describes the current document **and**
    /// the exact revision it was read from.
    ///
    /// Identity alone is not enough: a same-URL Reload keeps the identity while replacing the
    /// text, so an identity-only cache would hand ⌘E an old range to index into new content.
    func usableCachedEditorSelection() -> NSRange? {
        guard let known = editorFindHost.latestKnownEditorSelection,
              known.documentIdentity == activeEditorDocumentIdentity,
              known.sourceRevision == shownSession.version,
              NSMaxRange(known.range) <= (shownSession.text as NSString).length
        else { return nil }
        return known.range
    }

    /// The editor's real selection, caching it for the window-less fallback.
    ///
    /// Reads the editor view itself rather than the last *published* navigation: a published
    /// request can still be pending or rejected inside EditorKit, so trusting it would let
    /// ⌘E copy a range the editor never applied.
    ///
    /// The range is accepted only with matching **provenance**. A native selection is an
    /// offset into whatever source the editor currently holds; during a document switch or a
    /// same-URL Reload that is still the previous content, so stamping it with App's current
    /// identity would let ⌘E index new text with an old range. Identity, installed state, and
    /// the App-owned source revision must all agree before the range is usable.
    func appliedEditorSelectionUTF16() -> NSRange? {
        guard let applied = EditorSelectionProbe.keyWindowAppliedEditorSelection(),
              EditorFindAppliedSelectionPolicy.accepts(
                  applied, identity: activeEditorDocumentIdentity,
                  revision: shownSession.version, textUTF16Length: (shownSession.text as NSString).length
              )
        else { return nil }
        editorFindHost.latestKnownEditorSelection = EditorFindCachedSelection(
            documentIdentity: applied.documentIdentity, sourceRevision: shownSession.version, range: applied.range
        )
        return applied.range
    }

    func currentEditorSelectionUTF16() -> NSRange {
        appliedEditorSelectionUTF16() ?? usableCachedEditorSelection() ?? NSRange(location: 0, length: 0)
    }

    /// Whether the **key** window reports find-bar chrome focus of its own.
    ///
    /// Reads only the key window's entry: another window's focus is real, but it is not focus
    /// in the window the user is typing in, so it grants nothing here. The key window comes
    /// through the same seams `editorFindKeyWindow()` uses — an installed `keyWindowOverride`
    /// is authoritative, then `keyWindowNumberOverride`, then `NSApp.keyWindow`.
    func hasKeyWindowFindChromeFocus() -> Bool {
        let keyWindowNumber = editorFindHost.keyWindowOverride?()?.windowNumber
            ?? (editorFindHost.keyWindowOverride != nil
                ? nil
                : (editorFindHost.keyWindowNumberOverride ?? NSApp.keyWindow?.windowNumber))
        return keyWindowNumber.flatMap { editorFindHost.chromeFocusByWindow[$0] } != nil
    }

    /// Records what one window's find bar reports about its own SwiftUI focus.
    ///
    /// Writes only that window's entry, in both directions: a background window can neither
    /// clear nor overwrite another window's live report. `nil` removes the entry.
    ///
    /// A report without a window number is dropped — it could never be matched against the
    /// key window, and it has no owner to scope a later clear to.
    func setEditorFindChromeFocus(_ focus: EditorFindChromeFocus?, inWindowNumber windowNumber: Int?) {
        guard let windowNumber, editorFindHost.chromeFocusByWindow[windowNumber] != focus else { return }
        editorFindHost.chromeFocusByWindow[windowNumber] = focus
        advanceEditorReplaceAuthorityGeneration()
        objectWillChange.send()
    }

    /// Drops every chrome focus report in this façade's Find host.
    ///
    /// Used only where the bar is actually gone — Escape / Done, the last document closing,
    /// and workspace close. Switching between documents is
    /// deliberately **not** one of them: F4b keeps the bar open across a file switch, so the
    /// focus reports still describe live chrome.
    func clearEditorFindChromeFocus() {
        guard !editorFindHost.chromeFocusByWindow.isEmpty else { return }
        editorFindHost.chromeFocusByWindow.removeAll()
        advanceEditorReplaceAuthorityGeneration()
        objectWillChange.send()
    }

    /// `NSApp.keyWindow`, or the test override. An installed override is authoritative even
    /// when it designates no window.
    func editorFindKeyWindow() -> NSWindow? {
        editorFindHost.keyWindowOverride != nil ? editorFindHost.keyWindowOverride?() : NSApp.keyWindow
    }

    /// Escape reaching find-bar chrome through the responder chain must not close the bar
    /// while **either** owned field composes. A field editor that declines `cancelOperation:`
    /// lets the event bubble past it, so the guard is re-checked here against live AppKit
    /// state (the marked-text owner registry), never a cached flag.
    func keyWindowFindFieldIsComposing() -> Bool {
        guard let keyWindow = editorFindKeyWindow() else { return false }
        return editorFindHost.replaceMarkedTextOwners.hasMarkedText(in: ObjectIdentifier(keyWindow))
    }

    /// A focused row control is leaving `window`. Without a hand-off, focus falls to the window
    /// itself and ⌘F, ⌘G, ⌘E, Find and Replace… and typing all silently stop working.
    ///
    /// - Cancel unmounting while the row stays (preparation ended, superseded, or committed)
    ///   hands focus to Replace All, or to the replacement field when Replace All is disabled.
    /// - Anything unmounting because the row collapsed goes to the query field.
    /// - A closing bar needs nothing here: closing already returns focus to the editor.
    ///
    /// Focus moves directly, with no focus token or receipt.
    func handOffEditorReplaceFocus(fromRemoved identifier: String, in window: NSWindow) {
        let ui = editorFindHost.ui
        guard ui.isBarVisible, let root = window.contentView else { return }
        var targets: [String] = []
        if ui.isReplaceExpanded, identifier == EditorFindAccessibility.replaceCancelButton {
            // Read App state, not the button: SwiftUI may disable it later in this same update.
            if editorReplaceHasQuery, ui.replacementValidity == .valid {
                targets.append(EditorFindAccessibility.replaceAllButton)
            }
            targets.append(EditorFindAccessibility.replacementField)
        }
        targets.append(EditorFindAccessibility.queryField)
        for target in targets where target != identifier {
            if let view = EditorFindResponderSupport.ownedView(target, under: root),
               window.makeFirstResponder(view)
            { return }
        }
    }

    /// A blocked message names a §5.6 fence; once that fence no longer holds for the current
    /// document (for example the autosave's own disk inspection settled), the message is
    /// withdrawn. Evaluated only while a blocked message is shown, on a later main turn so it
    /// never publishes inside a view update.
    func scheduleStaleEditorReplaceBlockedStatusCheck() {
        guard editorFindHost.replaceStatus?.blockedReason != nil,
              !editorFindHost.isBlockedStatusCheckPending else { return }
        editorFindHost.isBlockedStatusCheckPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            editorFindHost.isBlockedStatusCheckPending = false
            guard let reason = editorFindHost.replaceStatus?.blockedReason,
                  editorReplaceAuthorizationDecision(for: shownSession) != .refused(reason)
            else { return }
            clearEditorReplaceStatus()
        }
    }

    func allFacadesIncludingSelf() -> [AppState] {
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) { facades.insert(self, at: 0) }
        return facades
    }
}
