import AppKit
import EditorKit
import Foundation
import MarkdownCore

/// Document-lifecycle notifications for in-document find: edits, external replacement,
/// identity rekey, workspace-search hand-off, document switch, and workspace close.
///
/// Every entry point either rebinds the controller to the current document or fences it,
/// so a find generation started under older state can never publish navigation afterwards.
@MainActor
extension AppState {
    func notifyEditorFindDocumentDidChange() {
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        cancelPublishedFindNavigationOnSharedChannel()
        let session = shownSession
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity,
            text: session.text,
            revision: UInt64(max(0, session.version))
        )
        if editorFindHost.controller.documentBinding.identity != binding.identity {
            editorFindHost.controller.rebindDocument(binding)
        } else {
            editorFindHost.controller.documentTextDidChange(text: binding.text, revision: binding.revision)
        }
        // Counter refresh arrives via onSessionDidChange when the recompute finishes.
    }

    /// Text/revision changed for the same session identity without going through
    /// `applyDocumentText` (External Reload, Keep Mine, clean auto-adoption).
    func notifyEditorFindExternalContentDidReplace() {
        advanceEditorReplaceAuthorityGeneration()
        // §5.1: values and expansion stay; progress and the last result do not.
        clearEditorReplaceStatus()
        notifyEditorFindDocumentDidChange()
    }

    func notifyEditorFindExternalContentDidReplace(inWindowsShowing session: DocumentSession) {
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) {
            facades.insert(self, at: 0)
        }
        for facade in facades where facade.shownSession === session {
            facade.notifyEditorFindExternalContentDidReplace()
        }
    }

    /// URL / retained identity rekey (rename, move, Save Copy adoption) without a full
    /// document switch — rebind so Find identity tracks the new URL.
    func notifyEditorFindDocumentIdentityDidRekey() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else {
            // Still drop any published nav under the old identity.
            cancelPublishedFindNavigationOnSharedChannel()
            editorFindHost.latestKnownEditorSelection = nil
            return
        }
        ensureEditorFindSessionObserverInstalled()
        cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.latestKnownEditorSelection = nil
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity,
            text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
        editorFindHost.controller.rebindDocument(binding)
    }

    /// A rekey of a shared session reaches every window showing it: each façade has its own
    /// Find host, and a sibling left bound to the old identity would keep searching and
    /// replacing under a document that no longer owns the session's state.
    func notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing session: DocumentSession) {
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) {
            facades.insert(self, at: 0)
        }
        for facade in facades where facade.shownSession === session {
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
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else {
            return
        }
        ensureEditorFindSessionObserverInstalled()
        syncEditorFindControllerDocument()
        yieldEditorFindNavigation(caretAnchorUTF16: selection.location)
    }

    /// Gives up find's claim on the editor selection without losing the query.
    ///
    /// Re-runs the retained query as a counter-only (`.patternOnly`) generation: that cancels
    /// in-flight work, drops any unpublished navigation and pending step intent, publishes a
    /// cancel on the shared channel through `onSessionDidChange`, and still refreshes the
    /// counter. The first later ⌘G activates the match at the new anchor instead of stepping
    /// past it.
    func yieldEditorFindNavigation(caretAnchorUTF16 anchor: Int?) {
        guard let query = editorFindHost.controller.query, !query.pattern.isEmpty else {
            editorFindHost.controller.cancelInFlightWork()
            cancelPublishedFindNavigationOnSharedChannel()
            return
        }
        if let anchor {
            editorFindHost.controller.setCaretAnchor(anchor)
        }
        editorFindHost.controller.setQuery(query, emitsNavigation: false)
    }

    func notifyEditorFindDocumentDidSwitch() {
        advanceEditorReplaceAuthorityGeneration()
        // §5.1: the bar, its expansion, and both values survive a switch; no intent does.
        clearEditorReplaceStatus()
        // Drop selection cache — ranges are document-scoped.
        editorFindHost.latestKnownEditorSelection = nil
        cancelPublishedFindNavigationOnSharedChannel()

        if !hasOpenDocument {
            editorFindHost.controller.clearForNoDocument()
            var ui = editorFindHost.ui
            ui.closeBar()
            // No document: close and collapse, but keep query/replacement as workspace memory.
            ui.isReplaceExpanded = false
            ui.applySessionPresentation(nil)
            setEditorFindUI(ui)
            clearEditorFindChromeFocus()
            return
        }
        ensureEditorFindSessionObserverInstalled()
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity,
            text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
        if editorFindHost.ui.isBarVisible {
            var ui = editorFindHost.ui
            ui.resetChromeKeepingQuery()
            setEditorFindUI(ui)
            // Rebind re-runs the retained controller query with `.rebind` (counter only).
            editorFindHost.controller.rebindDocument(binding)
        } else if editorFindHost.controller.query != nil {
            editorFindHost.controller.rebindDocument(binding)
        }
    }

    func notifyEditorFindWorkspaceDidClose() {
        advanceEditorReplaceAuthorityGeneration()
        // clearForNoDocument clears controller query + session so the next open does not
        // re-run a background find against a new document.
        cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.controller.clearForNoDocument()
        editorFindHost.latestKnownEditorSelection = nil
        var ui = editorFindHost.ui
        ui.closeBar()
        ui.queryText = ""
        // Workspace close / switch: collapse and clear the replacement value too (§5.1).
        ui.isReplaceExpanded = false
        ui.replacementText = ""
        ui.replacementValidity = .valid
        ui.applySessionPresentation(nil)
        setEditorFindUI(ui)
        setEditorReplaceReplacement("")
        clearEditorReplaceStatus()
        clearEditorFindChromeFocus()
    }
}
