import AppKit
import EditorKit
import MarkdownCore
import SwiftUI

/// Workspace content-search chrome (WS3C Search mode).
///
/// Query publication goes through AppState UI helpers into the existing
/// `setWorkspaceSearchQuery` / `clearWorkspaceSearch` contract.
/// Results use a pure presentation model (`WorkspaceSearchResultsPresentation`) rendered in a
/// lazy `List` (WS3C PR B). Keyboard routing (PR C): query-field ↓ selects the first result and
/// focuses the list; ↑/↓ move without wrapping; Return activates via authority-gated lookup;
/// Escape returns field→editor (keeps query/results) or results→field.
///
/// Query-field focus is AppKit first-responder routing on the owned Search `NSTextField`
/// (`WorkspaceSearchQueryField`), **not** SwiftUI `FocusState` for that control. Only the
/// hosting key window may apply a `focusRequestID`; key state and field binding are re-read live
/// after every suspension (`WindowKeyStateTracker`). Results routing uses a concrete, window-local
/// AppKit responder for ↑/↓/Return/Escape after ↓ from the field or a mouse activation; SwiftUI
/// logical focus cannot claim readiness without that responder (click modality matches keyboard).
///
/// **Keyboard smoke (merge gate for PR C):** the hosted smoke drives **real `NSEvent`s**
/// (`window.sendEvent`) — field ↓ through the field editor's `doCommandBy`, ↑/↓/Return/Escape
/// through the results key responder, and a real click on a backing table row — so the gate
/// detects silent native-table fallback. XCUITest in WS4 re-covers the same keys out of process.
struct WorkspaceSearchSidebar: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        WorkspaceSearchSidebarContent(searchStore: appState.windowState.workspaceSearchStore)
    }
}

/// The only view that observes `WorkspaceSearchStore`: search state does not publish the window.
private struct WorkspaceSearchSidebarContent: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var searchStore: WorkspaceSearchStore
    @StateObject private var windowKeyState = WindowKeyStateTracker()
    /// Cancelable attempt ownership is deliberately non-published: scheduling focus from a
    /// mount/update callback must not mutate SwiftUI view state during that update.
    @StateObject private var focusAttemptController = WorkspaceSearchFocusAttemptController()
    @StateObject private var resultsFocusRestorationController = WorkspaceSearchFocusAttemptController()
    @StateObject private var resultsKeyRouter = WorkspaceSearchKeyRouterController()
    /// Selected match row stays view-local (activation uses retained search payload lookup).
    @State private var selectedResultRowID: WorkspaceSearchResultRowID?
    /// Logical results-route ownership; the concrete AppKit key router below is authoritative.
    @State private var isResultsFocused = false
    /// Keep the observable routing claim false until the concrete AppKit results responder owns
    /// key delivery.
    @State private var isResultsRoutingReady = false
    /// Monotonic focus intent: every deliberate raise/lower bumps it so the queued
    /// post-handoff re-assert in `moveDownFromQueryField` cannot override a newer intent
    /// (Escape, ⌘⇧F, or generation change landing between queueing and running).
    @State private var resultsFocusIntentToken: UInt64 = 0
    /// View-instance epoch invalidates work that resumes after this sidebar disappears.
    @State private var resultsFocusLifecycleEpoch: UInt64 = 0
    /// The first results Escape owns an asynchronous results→query handoff. Until the query
    /// field actually owns first responder, a second Escape can still arrive at the results
    /// router and must complete the query→editor transition directly.
    @State private var isResultsToQueryHandoffPending = false
    /// Memoized pure presentation. Rebuilds only when the exact presenter inputs change
    /// (plain `Equatable`, copy-on-write-cheap while arrays are untouched), so in-place
    /// rewrites can never serve stale rows. The inputs include the streamed progress counts,
    /// which change on every completed file, so the rows come from `sectionsCache`: a
    /// progress-only update reuses every section and an appended file builds one.
    @State private var presentationMemoInputs: WorkspaceSearchResultsPresentationInputs?
    @State private var presentationMemoValue = WorkspaceSearchResultsPresentation.empty
    @State private var sectionsCache = WorkspaceSearchResultSectionsCache()
    #if DEBUG
        @State private var debugFocusSurface = "unknown"
        @State private var debugReducerEvent = "none"
        @State private var debugReducerSequence: UInt64 = 0
        @State private var debugActivationSequence: UInt64 = 0
        @State private var debugActivationState = "idle"
        @State private var debugEscapeState = "idle"
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            queryField
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

            WorkspaceSearchResultsList(
                presentation: presentationMemoValue,
                queryGeneration: searchStore.state.queryGeneration,
                selectedRowID: resultsSelectionBinding,
                isResultsFocused: $isResultsFocused,
                keyRouter: resultsKeyRouter,
                onActivateRow: { [appState] rowID in
                    guard let lookup = WorkspaceSearchResultsPresenter.activationLookup(
                        rowID: rowID, searchState: searchStore.state
                    ) else { return false }
                    return appState.activateWorkspaceSearchResult(
                        context: lookup.context, fileResult: lookup.fileResult, match: lookup.match
                    )
                },
                onRetrySearch: { [appState] in
                    if searchStore.state.activeQuery != nil {
                        appState.restartActiveWorkspaceSearchWithFreshOverlays()
                    } else {
                        appState.publishWorkspaceSearchQueryFromUI()
                    }
                },
                onEscapeToQueryField: { focusQueryFieldFromResults() },
                onFocusTraversal: { cancelResultsToQueryHandoffForTraversal() },
                onActivationResolved: { restoreResultsFocusAfterActivation($0) },
                onKeyboardSelectionHandled: { recordKeyboardSelectionHandled($0) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WindowKeyStateReader(tracker: windowKeyState))
        .onAppear {
            refreshResultsPresentationMemo()
            scheduleFocusAttempt()
            publishKeyboardSmokeProbe()
        }
        .task(id: appState.windowState.workspaceSearchUI.focusRequestID) {
            await Task.yield()
            scheduleFocusAttempt()
        }
        .onDisappear { handleDisappear() }
        .onChange(of: appState.windowState.workspaceSearchUI.focusRequestID) { _, _ in
            setResultsToQueryHandoffPending(false)
            lowerResultsFocus()
            scheduleFocusAttempt()
        }
        .onChange(of: windowKeyState.keyEpoch) { _, _ in scheduleFocusAttempt() }
        .onChange(of: windowKeyState.searchFieldMountEpoch) { _, _ in scheduleFocusAttempt() }
        .onChange(of: appState.windowState.workspaceSearchFocusKeyEpoch) { _, _ in scheduleFocusAttempt() }
        .onChange(of: searchStore.state.queryGeneration) { _, _ in
            resetSelectionForNewQuery()
        }
        .onChange(of: isResultsFocused) { _, _ in
            publishKeyboardSmokeProbe()
            Task { @MainActor in refreshDebugFocusSurface() }
        }
        .onChange(of: selectedResultRowID) { _, _ in publishKeyboardSmokeProbe() }
        .onChange(of: searchStore.state) { _, _ in
            refreshResultsPresentationMemo()
            dropStaleSelectionIfNeeded()
        }
        .onChange(of: appState.windowState.workspaceSearchUI.queryText) { _, newValue in
            if newValue.isEmpty { resetSelectionForNewQuery() } else { refreshResultsPresentationMemo() }
        }
        .onChange(of: appState.canUseWorkspaceSearch) { _, _ in refreshResultsPresentationMemo() }
        .onChange(of: appState.isWorkspaceSearchReady) { _, _ in refreshResultsPresentationMemo() }
        #if DEBUG
            .overlay(alignment: .topLeading) {
                WorkspaceSearchDebugOverlay(
                    focusSurface: debugFocusSurface, reducerSequence: debugReducerSequence,
                    reducerEvent: debugReducerEvent, activationSequence: debugActivationSequence,
                    activationState: debugActivationState, escapeState: debugEscapeState
                )
            }
        #endif
    }

    private func handleDisappear() {
        resultsFocusLifecycleEpoch &+= 1
        resultsFocusIntentToken &+= 1
        setResultsToQueryHandoffPending(false)
        isResultsRoutingReady = false
        focusAttemptController.cancel()
        resultsFocusRestorationController.cancel()
    }

    private func resetSelectionForNewQuery() {
        cancelResultsToQueryHandoff()
        selectedResultRowID = nil
        lowerResultsFocus()
        refreshResultsPresentationMemo()
    }

    /// List/button selection also claims the results keyboard surface so click-then-↑/↓
    /// uses the pure reducer (stale-gating) instead of native table navigation alone.
    private var resultsSelectionBinding: Binding<WorkspaceSearchResultRowID?> {
        Binding(
            get: { selectedResultRowID },
            set: { newValue in
                let changed = newValue != selectedResultRowID
                selectedResultRowID = newValue
                if newValue != nil {
                    focusAttemptController.cancel()
                    setResultsToQueryHandoffPending(false)
                    if changed { resultsFocusIntentToken &+= 1 }
                    isResultsFocused = true
                    isResultsRoutingReady = resultsKeyRouter.requestFocus()
                }
                publishKeyboardSmokeProbe()
            }
        )
    }

    /// Deliberately releases the results keyboard surface and invalidates any queued re-assert.
    private func lowerResultsFocus() {
        resultsFocusIntentToken &+= 1
        isResultsRoutingReady = false
        isResultsFocused = false
        publishKeyboardSmokeProbe()
    }

    private func publishKeyboardSmokeProbe() {
        #if DEBUG
            WorkspaceSearchKeyboardSmokeProbe.publish(
                selection: selectedResultRowID,
                resultsFocused: resultsKeyRouter.isFirstResponder && isResultsRoutingReady
            )
        #endif
    }

    private func refreshDebugFocusSurface() {
        #if DEBUG
            if resultsKeyRouter.isFirstResponder, isResultsRoutingReady {
                debugFocusSurface = "results"
            } else if let window = windowKeyState.window,
                      WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                          in: window, expectedField: windowKeyState.resolvedSearchField()
                      )
            {
                debugFocusSurface = "query"
            } else {
                debugFocusSurface = "other"
            }
        #endif
    }

    private func refreshResultsPresentationMemo() {
        let inputs = WorkspaceSearchResultsPresentationInputs(
            searchState: searchStore.state,
            queryText: appState.windowState.workspaceSearchUI.queryText,
            canUseWorkspaceSearch: appState.canUseWorkspaceSearch,
            isWorkspaceSearchReady: appState.isWorkspaceSearchReady
        )
        guard presentationMemoInputs != inputs else { return }
        presentationMemoInputs = inputs
        presentationMemoValue = WorkspaceSearchResultsPresenter.make(inputs, sections: sectionsCache)
    }
}

private extension WorkspaceSearchSidebarContent {
    var queryField: some View {
        WorkspaceSearchQueryHeader(
            queryText: Binding(
                get: { appState.windowState.workspaceSearchUI.queryText },
                set: { appState.updateWorkspaceSearchQueryText($0) }
            ),
            matchCase: Binding(
                get: { appState.windowState.workspaceSearchUI.matchCase },
                set: { appState.setWorkspaceSearchMatchCase($0) }
            ),
            wholeWord: Binding(
                get: { appState.windowState.workspaceSearchUI.wholeWord },
                set: { appState.setWorkspaceSearchWholeWord($0) }
            ),
            windowKeyState: windowKeyState,
            isEnabled: appState.canUseWorkspaceSearch,
            onMoveDownToResults: { moveDownFromQueryField() },
            onEscapeToEditor: { escapeFromQueryFieldToEditor() },
            onFocusTraversal: { cancelResultsToQueryHandoffForTraversal() }
        )
    }

    /// Query-field ↓: select first result and move keyboard focus into the list.
    ///
    /// Focus handoff: (1) clear AppKit field-editor first responder, (2) write selection,
    /// (3) claim the concrete results responder on the next AppKit turn after
    /// `makeFirstResponder(nil)` (field editor otherwise keeps arrows). Owner / hosted smoke
    /// verifies this sequence; WS4 XCUITest remains the long-term automation home.
    func moveDownFromQueryField() {
        refreshResultsPresentationMemo()
        let ordered = WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentationMemoValue)
        guard !ordered.isEmpty else { return }
        focusAttemptController.cancel()
        setResultsToQueryHandoffPending(false)
        windowKeyState.window?.makeFirstResponder(nil)
        selectedResultRowID = WorkspaceSearchSelectionNavigation.reduce(
            selection: selectedResultRowID, action: .selectFirst,
            orderedIDs: ordered, queryGeneration: searchStore.state.queryGeneration
        )
        recordKeyboardSelectionHandled(.selectFirst)
        resultsFocusIntentToken &+= 1
        let intentToken = resultsFocusIntentToken
        isResultsRoutingReady = false
        isResultsFocused = true
        publishKeyboardSmokeProbe()
        Task { @MainActor in
            guard resultsFocusIntentToken == intentToken else { return }
            await Task.yield()
            guard resultsFocusIntentToken == intentToken, resultsKeyRouter.requestFocus() else { return }
            isResultsRoutingReady = true
            publishKeyboardSmokeProbe()
            refreshDebugFocusSurface()
        }
    }

    /// Query-field Escape: focus editor; keep query text and search results intact.
    func escapeFromQueryFieldToEditor() {
        focusAttemptController.cancel()
        resultsFocusRestorationController.cancel()
        setResultsToQueryHandoffPending(false)
        lowerResultsFocus()
        #if DEBUG
            debugEscapeState = "editor"
        #endif
        appState.requestEditorFocus()
    }

    /// Results Escape: return focus to the owned Search field without clearing selection state.
    func focusQueryFieldFromResults() {
        if isResultsToQueryHandoffPending {
            escapeFromQueryFieldToEditor()
            return
        }
        setResultsToQueryHandoffPending(true)
        lowerResultsFocus()
        #if DEBUG
            debugEscapeState = "query"
        #endif
        scheduleFocusAttempt(forceQueryField: true)
    }

    func dropStaleSelectionIfNeeded() {
        let ordered = WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentationMemoValue)
        let resolved = WorkspaceSearchSelectionNavigation.resolvedSelection(
            selectedResultRowID, orderedIDs: ordered,
            queryGeneration: searchStore.state.queryGeneration
        )
        if resolved != selectedResultRowID {
            selectedResultRowID = resolved
            publishKeyboardSmokeProbe()
        }
    }

    /// Tab traversal is a newer focus intent than a pending results→query Escape. Invalidate and
    /// cancel that forced loop before AppKit chooses the adjacent key view, or its next retry can
    /// overwrite the traversal.
    func cancelResultsToQueryHandoffForTraversal() {
        appState.supersedeWorkspaceSearchFocusRequest(appState.windowState.workspaceSearchUI.focusRequestID)
        focusAttemptController.cancel()
        if isResultsToQueryHandoffPending {
            setResultsToQueryHandoffPending(false)
            #if DEBUG
                WorkspaceSearchKeyboardSmokeProbe.recordHandoffCancellation()
            #endif
        }
        lowerResultsFocus()
    }

    func cancelResultsToQueryHandoff() {
        #if DEBUG
            WorkspaceSearchKeyboardSmokeProbe.recordHandoffCancellationCheck()
        #endif
        guard isResultsToQueryHandoffPending else { return }
        focusAttemptController.cancel(kind: .forcedHandoff)
        setResultsToQueryHandoffPending(false)
        #if DEBUG
            WorkspaceSearchKeyboardSmokeProbe.recordHandoffCancellation()
        #endif
    }

    func recordKeyboardSelectionHandled(_ action: WorkspaceSearchSelectionAction) {
        #if DEBUG
            debugReducerSequence &+= 1
            WorkspaceSearchKeyboardSmokeProbe.recordReducer(action)
            debugReducerEvent = "\(action)"
        #endif
    }

    func setResultsToQueryHandoffPending(_ isPending: Bool) {
        isResultsToQueryHandoffPending = isPending
        #if DEBUG
            WorkspaceSearchKeyboardSmokeProbe.publishHandoffPending(isPending)
        #endif
    }

    /// Editor navigation must briefly claim first responder to install and reveal the exact
    /// range. Restore the Search results surface on the next main turn so the activation key or
    /// click does not strand subsequent arrows/Escape in the editor. The intent token prevents a
    /// newer Escape, shortcut, or generation change from being overwritten by this handoff.
    func restoreResultsFocusAfterActivation(_ didActivate: Bool) {
        setResultsToQueryHandoffPending(false)
        #if DEBUG
            debugActivationSequence &+= 1
            debugActivationState = didActivate ? "restoring" : "rejected"
        #endif
        focusAttemptController.cancel()
        resultsFocusIntentToken &+= 1
        // A rejected authority/fingerprint/read never transfers focus to the editor. Reassert
        // the current results route in this event turn, but never schedule a delayed fallback
        // that could steal later clicks.
        guard didActivate else {
            resultsFocusRestorationController.cancel()
            isResultsFocused = true
            isResultsRoutingReady = resultsKeyRouter.requestFocus()
            publishKeyboardSmokeProbe()
            refreshDebugFocusSurface()
            return
        }
        let intentToken = resultsFocusIntentToken
        let lifecycleEpoch = resultsFocusLifecycleEpoch
        isResultsRoutingReady = false
        isResultsFocused = false
        publishKeyboardSmokeProbe()
        refreshDebugFocusSurface()
        let tracker = windowKeyState
        resultsFocusRestorationController.replace {
            let didRestore = await WorkspaceSearchFocusAttemptLoop.restoreResultsAfterActivation(
                tracker: tracker, keyRouter: resultsKeyRouter,
                isCurrent: {
                    !Task.isCancelled && resultsFocusIntentToken == intentToken
                        && resultsFocusLifecycleEpoch == lifecycleEpoch
                },
                onClaimResultsFocus: { isResultsFocused = true }
            )
            if didRestore {
                isResultsRoutingReady = true
                #if DEBUG
                    debugActivationState = "results"
                #endif
                publishKeyboardSmokeProbe()
                refreshDebugFocusSurface()
            }
        }
    }

    /// Starts or replaces a cancelable, request-scoped focus attempt for this window.
    /// The bounded retry loop lives in `WorkspaceSearchFocusAttemptLoop`.
    ///
    /// - Parameter forceQueryField: When true (Escape from results), focus the owned Search field
    ///   even when the global `focusRequestID` was already marked applied (⌘⇧F receipt).
    func scheduleFocusAttempt(forceQueryField: Bool = false) {
        let tracker = windowKeyState
        let appState = appState
        let requestID = appState.windowState.workspaceSearchUI.focusRequestID
        if !forceQueryField, !WorkspaceSearchFocusArbitration.shouldApplyFocus(
            requestID: requestID, appliedID: appState.windowState.workspaceSearchUI.focusAppliedID,
            supersededID: appState.windowState.workspaceSearchUI.focusSupersededID, isKeyWindow: true
        ) {
            focusAttemptController.cancel(kind: .requestedFocus)
            return
        }
        let handoffIntentToken = resultsFocusIntentToken
        let kind: WorkspaceSearchFocusAttemptController.AttemptKind = forceQueryField ? .forcedHandoff : .requestedFocus
        let didInstall = focusAttemptController.replace(
            kind: kind, token: forceQueryField ? handoffIntentToken : requestID
        ) {
            await WorkspaceSearchFocusAttemptLoop.run(
                appState: appState, tracker: tracker, attemptID: requestID, force: forceQueryField
            )
            if forceQueryField, resultsFocusIntentToken == handoffIntentToken {
                setResultsToQueryHandoffPending(false)
            }
            refreshDebugFocusSurface()
        }
        #if DEBUG
            if didInstall, kind == .requestedFocus {
                WorkspaceSearchKeyboardSmokeProbe.recordRequestedFocusAttempt(requestID: requestID)
            }
        #endif
    }
}
