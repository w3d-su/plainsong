import AppKit
import Foundation
import MarkdownCore

@MainActor
extension AppState {
    /// Folder workspace is required for content search (single-file mode stays disabled).
    var canUseWorkspaceSearch: Bool {
        workspaceRootURL != nil
    }

    /// Snapshot + root authority are installed and match the current generation/root spelling.
    ///
    /// Opening a folder sets `workspaceRootURL` before the async scan finishes. Typing during that
    /// window records a generation-scoped pending resume instead of calling `startWorkspaceSearch`.
    var isWorkspaceSearchReady: Bool {
        guard canUseWorkspaceSearch,
              workspaceRootContext.workspaceSnapshot != nil,
              let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority
        else {
            return false
        }
        return workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority)
    }

    /// Selects Files or Search mode. Search is refused without an open folder workspace.
    /// Switching to Files keeps any still-valid search results and query chrome.
    /// Mode changes do **not** request search-field focus (only `focusWorkspaceSearch` does).
    func selectWorkspaceSidebarMode(_ mode: WorkspaceSidebarMode) {
        if mode == .search, !canUseWorkspaceSearch {
            return
        }
        guard windowState.workspaceSearchUI.mode != mode else { return }
        var ui = windowState.workspaceSearchUI
        ui.mode = mode
        windowState.workspaceSearchUI = ui
        resumeEditDrivenWorkspaceSearchRefreshIfNeeded()
    }

    /// Switches to Search and requests field focus. Repeated calls always increment the focus
    /// token so callers can explicitly re-focus the field even when already in Search mode.
    func focusWorkspaceSearch() {
        guard canUseWorkspaceSearch else { return }
        advanceEditorReplaceAuthorityGeneration()
        var ui = windowState.workspaceSearchUI
        ui.mode = .search
        ui.focusRequestID &+= 1
        windowState.workspaceSearchUI = ui
        resumeEditDrivenWorkspaceSearchRefreshIfNeeded()
        // Abandon pending Find-field focus so an older ⌘F async closure cannot steal
        // after ⇧⌘F (F7). Does not advance Find focusRequestID (token independence).
        supersedePendingEditorFindFocus()
    }

    /// `Command-Shift-F`: toggle Search/Files, focusing the query whenever Search is opened.
    /// A key window whose sidebar is hidden shows neither, so the press opens Search there.
    func toggleWorkspaceSearch() {
        guard canUseWorkspaceSearch else { return }
        if windowState.workspaceSearchUI.mode == .search, !isWorkspaceSidebarHiddenInKeyWindow {
            // Both directions of ⇧⌘F supersede Replace All. Only opening Search requests focus.
            advanceEditorReplaceAuthorityGeneration()
            selectWorkspaceSidebarMode(.files)
        } else {
            focusWorkspaceSearch()
        }
    }

    /// Records whether `window`'s split-view sidebar is hidden. The `HStack` shell never hides it.
    func setWorkspaceSidebarHidden(_ isHidden: Bool, in window: NSWindow) {
        if isHidden {
            windowState.workspaceSidebarHiddenWindows.add(window)
        } else {
            windowState.workspaceSidebarHiddenWindows.remove(window)
        }
    }

    var isWorkspaceSidebarHiddenInKeyWindow: Bool {
        windowState.workspaceSidebarHiddenWindows.allObjects.contains { isWorkspaceSearchFocusKeyWindow($0) }
    }

    /// Marks a focus request as consumed after the **key** window's owned Search `NSTextField`
    /// is the real first responder (AppKit routing, not SwiftUI `FocusState`).
    ///
    /// A background window must not call this for a token it ignored.
    /// Idempotent for older or already-applied tokens.
    func markWorkspaceSearchFocusApplied(_ requestID: UInt64) {
        guard requestID == windowState.workspaceSearchUI.focusRequestID,
              WorkspaceSearchFocusArbitration.shouldApplyFocus(
                  requestID: requestID,
                  appliedID: windowState.workspaceSearchUI.focusAppliedID,
                  supersededID: windowState.workspaceSearchUI.focusSupersededID,
                  isKeyWindow: true
              )
        else {
            return
        }
        var ui = windowState.workspaceSearchUI
        ui.focusAppliedID = requestID
        windowState.workspaceSearchUI = ui
    }

    /// Resolves an unapplied focus request as superseded by a newer Tab traversal. Unlike an
    /// applied receipt, this does not claim that any Search field became first responder.
    ///
    /// The App-owned receipt prevents remounted sidebars from replaying the
    /// request after the originating view-local controller is canceled. Every live retry
    /// re-reads this receipt after each suspension.
    func supersedeWorkspaceSearchFocusRequest(_ requestID: UInt64) {
        guard requestID == windowState.workspaceSearchUI.focusRequestID,
              requestID > windowState.workspaceSearchUI.focusAppliedID,
              requestID > windowState.workspaceSearchUI.focusSupersededID
        else {
            return
        }
        var ui = windowState.workspaceSearchUI
        ui.focusSupersededID = requestID
        windowState.workspaceSearchUI = ui
    }

    /// Live key-window eligibility for a hosting `NSWindow`.
    ///
    /// Always re-query after suspensions; never cache the Bool across `await`. Production uses
    /// `NSWindow.isKeyWindow`; tests may install `workspaceSearchFocusKeyWindowCheck`.
    func isWorkspaceSearchFocusKeyWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        if let check = windowState.workspaceSearchFocusKeyWindowCheck {
            return check(window)
        }
        return window.isKeyWindow
    }

    /// Notifies Search sidebars to re-evaluate pending focus after key eligibility changes
    /// without a new shortcut token (e.g. window activation or a test override flip).
    func refreshWorkspaceSearchFocusKeyRouting() {
        windowState.workspaceSearchFocusKeyEpoch &+= 1
    }

    /// Updates the search field and publishes through the existing debounced query contract.
    func updateWorkspaceSearchQueryText(_ text: String) {
        var ui = windowState.workspaceSearchUI
        ui.queryText = text
        windowState.workspaceSearchUI = ui
        publishWorkspaceSearchQueryFromUI()
    }

    func setWorkspaceSearchMatchCase(_ matchCase: Bool) {
        guard windowState.workspaceSearchUI.matchCase != matchCase else { return }
        var ui = windowState.workspaceSearchUI
        ui.matchCase = matchCase
        windowState.workspaceSearchUI = ui
        publishWorkspaceSearchQueryFromUI()
    }

    func setWorkspaceSearchWholeWord(_ wholeWord: Bool) {
        guard windowState.workspaceSearchUI.wholeWord != wholeWord else { return }
        var ui = windowState.workspaceSearchUI
        ui.wholeWord = wholeWord
        windowState.workspaceSearchUI = ui
        publishWorkspaceSearchQueryFromUI()
    }

    /// Builds a `TextSearchQuery` from UI chrome and starts or clears search.
    ///
    /// Empty text calls `clearWorkspaceSearch()`. Non-empty text only starts when the workspace
    /// search root is ready. While not ready, records `pendingResumeGeneration` for the current
    /// workspace generation so only that install may auto-resume. Ordinary reload refresh is
    /// separately armed only by a query that was actually active, never by UI text alone.
    func publishWorkspaceSearchQueryFromUI() {
        let text = windowState.workspaceSearchUI.queryText
        guard !text.isEmpty else {
            clearPendingWorkspaceSearchUIResume()
            clearWorkspaceSearch()
            return
        }
        guard canUseWorkspaceSearch else {
            clearPendingWorkspaceSearchUIResume()
            clearWorkspaceSearch()
            return
        }
        guard isWorkspaceSearchReady else {
            var ui = windowState.workspaceSearchUI
            ui.pendingResumeGeneration = workspaceRootContext.workspaceGeneration
            windowState.workspaceSearchUI = ui
            return
        }
        clearPendingWorkspaceSearchUIResume()
        setWorkspaceSearchQuery(windowState.workspaceSearchUI.makeTextSearchQuery())
    }

    /// Resumes a generation-scoped pending UI query after authority install.
    ///
    /// No-ops when there is no pending generation, the generation does not match the installed
    /// workspace generation, or the field was cleared. Does **not** re-search solely because the
    /// query field is non-empty after an ordinary reload; active-query refresh uses a separate,
    /// root-bound intent installed only after the newest successful capture.
    func resumePendingWorkspaceSearchFromUIIfNeeded() {
        guard let pendingGeneration = windowState.workspaceSearchUI.pendingResumeGeneration else { return }
        guard isWorkspaceSearchReady else { return }
        guard pendingGeneration == workspaceRootContext.workspaceGeneration else {
            clearPendingWorkspaceSearchUIResume()
            return
        }
        guard !windowState.workspaceSearchUI.queryText.isEmpty else {
            clearPendingWorkspaceSearchUIResume()
            return
        }
        clearPendingWorkspaceSearchUIResume()
        setWorkspaceSearchQuery(windowState.workspaceSearchUI.makeTextSearchQuery())
    }

    /// Rebinds an already-pending resume to the new workspace generation after a gen advance
    /// that still has not installed authority (open-scan cancellation / replacement scan).
    /// Does not create a new pending resume from a bare non-empty query field.
    func rebindPendingWorkspaceSearchUIResumeAfterGenerationAdvance() {
        guard windowState.workspaceSearchUI.pendingResumeGeneration != nil else { return }
        var ui = windowState.workspaceSearchUI
        if ui.queryText.isEmpty {
            ui.pendingResumeGeneration = nil
        } else {
            ui.pendingResumeGeneration = workspaceRootContext.workspaceGeneration
        }
        windowState.workspaceSearchUI = ui
    }

    /// Clears search chrome and returns to Files. Used on workspace close/switch only —
    /// switching sidebar mode to Files does not call this.
    ///
    /// Focus tokens are marked fully applied so a later Search picker entry cannot replay them.
    func resetWorkspaceSearchUIState() {
        let requestID = windowState.workspaceSearchUI.focusRequestID
        windowState.workspaceSearchUI = WorkspaceSearchUIState(
            focusRequestID: requestID,
            focusAppliedID: requestID,
            pendingResumeGeneration: nil
        )
    }

    private func clearPendingWorkspaceSearchUIResume() {
        guard windowState.workspaceSearchUI.pendingResumeGeneration != nil else { return }
        var ui = windowState.workspaceSearchUI
        ui.pendingResumeGeneration = nil
        windowState.workspaceSearchUI = ui
    }

    /// Restarts the active search once edits pause, or when the Search navigator next shows.
    func scheduleEditDrivenWorkspaceSearchRefresh() {
        windowState.workspaceSearchEditRefresh.task?.cancel()
        windowState.workspaceSearchEditRefresh.task = nil
        guard windowState.workspaceSearchUI.mode == .search else {
            windowState.workspaceSearchEditRefresh.isPendingUntilSearchShows = true
            return
        }
        let delay = windowState.workspaceSearchEditRefresh.delayNanoseconds
        windowState.workspaceSearchEditRefresh.task = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            windowState.workspaceSearchEditRefresh.task = nil
            restartActiveWorkspaceSearchWithFreshOverlays()
        }
    }

    /// Runs a refresh deferred while the Files navigator was showing.
    func resumeEditDrivenWorkspaceSearchRefreshIfNeeded() {
        guard windowState.workspaceSearchUI.mode == .search,
              windowState.workspaceSearchEditRefresh.isPendingUntilSearchShows else { return }
        windowState.workspaceSearchEditRefresh.isPendingUntilSearchShows = false
        restartActiveWorkspaceSearchWithFreshOverlays()
    }
}

/// Edit-driven refresh of an active workspace search
/// (`docs/decisions/2026-10-22-edit-driven-search-refresh-waits-for-a-pause.md`).
///
/// Every edit to a workspace document restarted the active search at once. Each restart
/// replaced `workspaceSearchState` with empty results (a whole-window publish and a flash of
/// "Waiting…" per keystroke) and, after the search debounce, re-read every candidate file.
/// It also ran while the Files navigator was showing, where nobody sees the results.
struct WorkspaceSearchEditRefresh {
    /// Typing pause after which an edit restarts the active search.
    var delayNanoseconds: UInt64 = 500_000_000
    var task: Task<Void, Never>?
    /// An edit arrived while the Search navigator was not showing.
    var isPendingUntilSearchShows = false

    mutating func cancel() {
        task?.cancel()
        task = nil
        isPendingUntilSearchShows = false
    }
}
