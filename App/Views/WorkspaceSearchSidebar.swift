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
    @StateObject private var windowKeyState = WindowKeyStateTracker()
    /// Cancelable attempt ownership is deliberately non-published: scheduling focus from a
    /// mount/update callback must not mutate SwiftUI view state during that update.
    @StateObject private var focusAttemptController = WorkspaceSearchFocusAttemptController()
    @StateObject private var resultsFocusRestorationController =
        WorkspaceSearchFocusAttemptController()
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
            VStack(alignment: .leading, spacing: 8) {
                queryField
                optionToggles
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 8)

            WorkspaceSearchResultsList(
                presentation: resultsPresentation,
                selectedRowID: resultsSelectionBinding,
                isResultsFocused: $isResultsFocused,
                keyRouter: resultsKeyRouter,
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
        .task(id: appState.workspaceSearchUI.focusRequestID) {
            await Task.yield()
            scheduleFocusAttempt()
        }
        .onDisappear {
            resultsFocusLifecycleEpoch &+= 1
            resultsFocusIntentToken &+= 1
            setResultsToQueryHandoffPending(false)
            isResultsRoutingReady = false
            focusAttemptController.cancel()
            resultsFocusRestorationController.cancel()
        }
        .onChange(of: appState.workspaceSearchUI.focusRequestID) { _, newRequestID in
            handleFocusRequestChange(newRequestID)
        }
        .onChange(of: windowKeyState.keyEpoch) { _, _ in
            scheduleFocusAttempt()
        }
        .onChange(of: windowKeyState.searchFieldMountEpoch) { _, _ in
            // Owned field registered after `.files → .search` without a key change.
            scheduleFocusAttempt()
        }
        .onChange(of: appState.workspaceSearchFocusKeyEpoch) { _, _ in
            scheduleFocusAttempt()
        }
        .onChange(of: appState.workspaceSearchState.queryGeneration) { _, _ in
            cancelResultsToQueryHandoff()
            selectedResultRowID = nil
            lowerResultsFocus()
            refreshResultsPresentationMemo()
        }
        .onChange(of: isResultsFocused) { _, _ in
            publishKeyboardSmokeProbe()
            Task { @MainActor in
                refreshDebugFocusSurface()
            }
        }
        .onChange(of: selectedResultRowID) { _, _ in
            publishKeyboardSmokeProbe()
        }
        .onChange(of: appState.workspaceSearchState) { _, _ in
            refreshResultsPresentationMemo()
            dropStaleSelectionIfNeeded()
        }
        .onChange(of: appState.workspaceSearchUI.queryText) { _, newValue in
            // clearWorkspaceSearch does not advance queryGeneration; still drop selection.
            if newValue.isEmpty {
                cancelResultsToQueryHandoff()
                selectedResultRowID = nil
                lowerResultsFocus()
            }
            refreshResultsPresentationMemo()
        }
        .onChange(of: appState.canUseWorkspaceSearch) { _, _ in
            refreshResultsPresentationMemo()
        }
        .onChange(of: appState.isWorkspaceSearchReady) { _, _ in
            refreshResultsPresentationMemo()
        }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            ZStack {
                Text("Workspace search focus \(debugFocusSurface)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("plainsong.debug.workspaceSearch.focusSurface")
                    .accessibilityLabel("Workspace search focus \(debugFocusSurface)")
                Text(
                    "Workspace search reducer \(debugReducerSequence) \(debugReducerEvent)"
                )
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("plainsong.debug.workspaceSearch.reducerEvent")
                .accessibilityLabel(
                    "Workspace search reducer \(debugReducerSequence) \(debugReducerEvent)"
                )
                Text(
                    "Workspace search activation \(debugActivationSequence) "
                        + debugActivationState
                )
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("plainsong.debug.workspaceSearch.activation")
                .accessibilityLabel(
                    "Workspace search activation \(debugActivationSequence) "
                        + debugActivationState
                )
                Text("Workspace search escape \(debugEscapeState)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("plainsong.debug.workspaceSearch.escape")
                    .accessibilityLabel("Workspace search escape \(debugEscapeState)")
            }
            .font(.system(size: 1))
            .frame(width: 1, height: 1)
            .opacity(0.001)
            .allowsHitTesting(false)
        }
        #endif
    }

    private var resultsPresentation: WorkspaceSearchResultsPresentation {
        presentationMemoValue
    }

    /// List/button selection also claims the results keyboard surface so click-then-↑/↓
    /// uses the pure reducer (stale-gating) instead of native table navigation alone.
    private var resultsSelectionBinding: Binding<WorkspaceSearchResultRowID?> {
        Binding(
            get: { selectedResultRowID },
            set: { newValue in
                let selectionChanged = newValue != selectedResultRowID
                selectedResultRowID = newValue
                if newValue != nil {
                    // A click is a newer results intent than an in-flight results→query
                    // Escape. Stop that forced loop before it can reclaim the query field.
                    focusAttemptController.cancel()
                    setResultsToQueryHandoffPending(false)
                    if selectionChanged {
                        resultsFocusIntentToken &+= 1
                    }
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
                          in: window,
                          expectedField: windowKeyState.resolvedSearchField()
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
            searchState: appState.workspaceSearchState,
            queryText: appState.workspaceSearchUI.queryText,
            canUseWorkspaceSearch: appState.canUseWorkspaceSearch,
            isWorkspaceSearchReady: appState.isWorkspaceSearchReady
        )
        guard presentationMemoInputs != inputs else { return }
        presentationMemoInputs = inputs
        presentationMemoValue = WorkspaceSearchResultsPresenter.make(inputs, sections: sectionsCache)
    }

    private var queryField: some View {
        HStack(spacing: 6) {
            SearchQueryMagnifierIcon()

            WorkspaceSearchQueryField(
                text: queryTextBinding,
                windowKeyState: windowKeyState,
                isEnabled: appState.canUseWorkspaceSearch,
                onMoveDownToResults: { moveDownFromQueryField() },
                onEscapeToEditor: { escapeFromQueryFieldToEditor() },
                onFocusTraversal: { cancelResultsToQueryHandoffForTraversal() }
            )
            .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)

            if !appState.workspaceSearchUI.queryText.isEmpty {
                Button {
                    appState.updateWorkspaceSearchQueryText("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(SearchQueryCapsuleBackground())
    }

    private var optionToggles: some View {
        HStack(spacing: 6) {
            Toggle(isOn: matchCaseBinding) {
                Text("Aa")
                    .font(.system(.callout, design: .rounded).weight(.semibold))
            }
            .toggleStyle(.button)
            .help("Match Case (off = smart case)")
            .accessibilityLabel("Match Case")
            .accessibilityIdentifier(WorkspaceSearchAccessibility.matchCase)
            .disabled(!appState.canUseWorkspaceSearch)

            Toggle(isOn: wholeWordBinding) {
                Text("Whole Word")
                    .font(.callout)
            }
            .toggleStyle(.button)
            .help("Match whole words only")
            .accessibilityLabel("Whole Word")
            .accessibilityIdentifier(WorkspaceSearchAccessibility.wholeWord)
            .disabled(!appState.canUseWorkspaceSearch)
        }
    }

    // MARK: - Keyboard surfaces (PR C)

    /// Query-field ↓: select first result and move keyboard focus into the list.
    ///
    /// Focus handoff: (1) clear AppKit field-editor first responder, (2) write selection,
    /// (3) claim the concrete results responder on the next AppKit turn after
    /// `makeFirstResponder(nil)` (field editor otherwise keeps arrows). Owner / hosted smoke
    /// verifies this sequence; WS4 XCUITest remains the long-term automation home.
    private func moveDownFromQueryField() {
        refreshResultsPresentationMemo()
        let ordered = WorkspaceSearchSelectionNavigation.orderedRowIDs(in: resultsPresentation)
        guard !ordered.isEmpty else { return }

        // Down is a newer results intent than any forced results→query retry still confirming
        // the field. Cancellation prevents its next turn from stealing focus back to Search.
        focusAttemptController.cancel()
        setResultsToQueryHandoffPending(false)

        // Drop the field editor before claiming results focus so ↓ is not re-handled by NSText.
        if let window = windowKeyState.window {
            window.makeFirstResponder(nil)
        }

        selectedResultRowID = WorkspaceSearchSelectionNavigation.reduce(
            selection: selectedResultRowID,
            action: .selectFirst,
            orderedIDs: ordered,
            queryGeneration: appState.workspaceSearchState.queryGeneration
        )
        recordKeyboardSelectionHandled(.selectFirst)
        resultsFocusIntentToken &+= 1
        let intentToken = resultsFocusIntentToken
        isResultsRoutingReady = false
        isResultsFocused = true
        publishKeyboardSmokeProbe()

        // Claim the concrete AppKit router after the current field-editor command returns.
        // Guarded by the intent token: a newer Escape/⌘⇧F/generation intent wins.
        Task { @MainActor in
            guard resultsFocusIntentToken == intentToken else { return }
            await Task.yield()
            guard resultsFocusIntentToken == intentToken else { return }
            guard resultsKeyRouter.requestFocus() else { return }
            isResultsRoutingReady = true
            publishKeyboardSmokeProbe()
            refreshDebugFocusSurface()
        }
    }

    /// Query-field Escape: focus editor; keep query text and search results intact.
    private func escapeFromQueryFieldToEditor() {
        // A rapid second Escape is a newer focus intent than the first Escape's forced
        // query-field retry loop. Cancel it before asking the editor to become first responder.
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
    private func focusQueryFieldFromResults() {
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

    private func dropStaleSelectionIfNeeded() {
        let ordered = WorkspaceSearchSelectionNavigation.orderedRowIDs(in: resultsPresentation)
        let resolved = WorkspaceSearchSelectionNavigation.resolvedSelection(
            selectedResultRowID,
            orderedIDs: ordered,
            queryGeneration: appState.workspaceSearchState.queryGeneration
        )
        if resolved != selectedResultRowID {
            selectedResultRowID = resolved
            publishKeyboardSmokeProbe()
        }
    }

    private var queryTextBinding: Binding<String> {
        Binding(
            get: { appState.workspaceSearchUI.queryText },
            set: { appState.updateWorkspaceSearchQueryText($0) }
        )
    }

    private var matchCaseBinding: Binding<Bool> {
        Binding(
            get: { appState.workspaceSearchUI.matchCase },
            set: { appState.setWorkspaceSearchMatchCase($0) }
        )
    }

    private var wholeWordBinding: Binding<Bool> {
        Binding(
            get: { appState.workspaceSearchUI.wholeWord },
            set: { appState.setWorkspaceSearchWholeWord($0) }
        )
    }
}

private extension WorkspaceSearchSidebar {
    func handleFocusRequestChange(_: UInt64) {
        // ⌘⇧F always targets the query field, not the results list.
        setResultsToQueryHandoffPending(false)
        lowerResultsFocus()
        scheduleFocusAttempt()
    }

    /// Tab traversal is a newer focus intent than a pending results→query Escape. Invalidate and
    /// cancel that forced loop before AppKit chooses the adjacent key view, or its next retry can
    /// overwrite the traversal.
    func cancelResultsToQueryHandoffForTraversal() {
        // Traversal is newer than either kind of Search-focus intent. Unlike generation changes,
        // it must also retire a repeated/programmatic requested-focus retry.
        appState.supersedeWorkspaceSearchFocusRequest(
            appState.workspaceSearchUI.focusRequestID
        )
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
            switch action {
            case .selectFirst:
                debugReducerEvent = "selectFirst"
            case .selectLast:
                debugReducerEvent = "selectLast"
            case .moveUp:
                debugReducerEvent = "moveUp"
            case .moveDown:
                debugReducerEvent = "moveDown"
            case .clear:
                debugReducerEvent = "clear"
            }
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

        // A rejected authority/fingerprint/read never transfers focus to the editor. Reassert
        // the current results route in this event turn, but never schedule a delayed fallback
        // that could steal later clicks.
        guard didActivate else {
            focusAttemptController.cancel()
            resultsFocusRestorationController.cancel()
            resultsFocusIntentToken &+= 1
            isResultsFocused = true
            isResultsRoutingReady = resultsKeyRouter.requestFocus()
            publishKeyboardSmokeProbe()
            refreshDebugFocusSurface()
            return
        }

        // Invalidate the pre-Return routing claim immediately. The acceptance probe may only
        // publish a new "results" state after this activation's editor handoff completes.
        focusAttemptController.cancel()
        resultsFocusIntentToken &+= 1
        let intentToken = resultsFocusIntentToken
        let lifecycleEpoch = resultsFocusLifecycleEpoch
        isResultsRoutingReady = false
        isResultsFocused = false
        publishKeyboardSmokeProbe()
        refreshDebugFocusSurface()
        let tracker = windowKeyState
        resultsFocusRestorationController.replace {
            guard !Task.isCancelled,
                  resultsFocusIntentToken == intentToken,
                  resultsFocusLifecycleEpoch == lifecycleEpoch
            else {
                return
            }
            if tracker.window?.containsMarkdownEditor != true {
                await restoreHostedResultsFocus(
                    intentToken: intentToken,
                    lifecycleEpoch: lifecycleEpoch
                )
                return
            }

            for _ in 0 ..< 180 {
                guard !Task.isCancelled,
                      resultsFocusIntentToken == intentToken,
                      resultsFocusLifecycleEpoch == lifecycleEpoch
                else {
                    return
                }
                if tracker.window?.isMarkdownEditorFirstResponder == true {
                    await restoreResultsFocusAfterEditorHandoff(
                        tracker: tracker,
                        intentToken: intentToken,
                        lifecycleEpoch: lifecycleEpoch
                    )
                    return
                }
                do {
                    try await Task.sleep(nanoseconds: 16_000_000)
                } catch {
                    return
                }
            }
        }
    }

    func restoreHostedResultsFocus(
        intentToken: UInt64,
        lifecycleEpoch: UInt64
    ) async {
        // Hosted sidebar tests have no editor responder to hand off through. Claim the same
        // concrete results responder without fabricating editor focus.
        await Task.yield()
        guard isCurrentResultsFocusIntent(intentToken, lifecycleEpoch: lifecycleEpoch) else {
            return
        }
        isResultsFocused = true
        guard resultsKeyRouter.requestFocus() else {
            return
        }
        publishCompletedActivationResultsFocus()
    }

    func restoreResultsFocusAfterEditorHandoff(
        tracker: WindowKeyStateTracker,
        intentToken: UInt64,
        lifecycleEpoch: UInt64
    ) async {
        await Task.yield()
        guard isCurrentResultsFocusIntent(intentToken, lifecycleEpoch: lifecycleEpoch),
              tracker.window?.isMarkdownEditorFirstResponder == true
        else {
            return
        }
        isResultsFocused = true
        guard resultsKeyRouter.requestFocus() else {
            return
        }

        // Require consecutive observations of the exact router, not merely "not editor", so a
        // click into another control can never produce a restoration false-green.
        var consecutiveResultsConfirmations = 0
        for _ in 0 ..< 180 {
            guard isCurrentResultsFocusIntent(intentToken, lifecycleEpoch: lifecycleEpoch) else {
                return
            }
            if resultsKeyRouter.isFirstResponder {
                consecutiveResultsConfirmations += 1
                if consecutiveResultsConfirmations >= 2 {
                    publishCompletedActivationResultsFocus()
                    return
                }
            } else {
                consecutiveResultsConfirmations = 0
            }
            do {
                try await Task.sleep(nanoseconds: 16_000_000)
            } catch {
                return
            }
        }
    }

    func isCurrentResultsFocusIntent(
        _ intentToken: UInt64,
        lifecycleEpoch: UInt64
    ) -> Bool {
        !Task.isCancelled
            && resultsFocusIntentToken == intentToken
            && resultsFocusLifecycleEpoch == lifecycleEpoch
    }

    func publishCompletedActivationResultsFocus() {
        isResultsRoutingReady = true
        #if DEBUG
            debugActivationState = "results"
        #endif
        publishKeyboardSmokeProbe()
        refreshDebugFocusSurface()
    }

    /// Starts or replaces a cancelable, request-scoped focus attempt for this window.
    /// The bounded retry loop lives in `WorkspaceSearchFocusAttemptLoop`.
    ///
    /// - Parameter forceQueryField: When true (Escape from results), focus the owned Search field
    ///   even when the global `focusRequestID` was already marked applied (⌘⇧F receipt).
    private func scheduleFocusAttempt(forceQueryField: Bool = false) {
        let tracker = windowKeyState
        let appState = appState
        let requestID = appState.workspaceSearchUI.focusRequestID
        let appliedID = appState.workspaceSearchUI.focusAppliedID

        if !forceQueryField {
            guard WorkspaceSearchFocusArbitration.shouldApplyFocus(
                requestID: requestID,
                appliedID: appliedID,
                supersededID: appState.workspaceSearchUI.focusSupersededID,
                isKeyWindow: true
            ) else {
                focusAttemptController.cancel(kind: .requestedFocus)
                return
            }
        }

        let force = forceQueryField
        let handoffIntentToken = resultsFocusIntentToken
        let attemptKind: WorkspaceSearchFocusAttemptController.AttemptKind =
            force ? .forcedHandoff : .requestedFocus
        let attemptToken = force ? handoffIntentToken : requestID
        let didInstall = focusAttemptController.replace(
            kind: attemptKind,
            token: attemptToken
        ) {
            await WorkspaceSearchFocusAttemptLoop.run(
                appState: appState,
                tracker: tracker,
                attemptID: requestID,
                force: force
            )
            // Pending describes only this live forced attempt. Clear it for every terminal path
            // (success, cancellation, or exhausted retries) while protecting a newer intent.
            if force, resultsFocusIntentToken == handoffIntentToken {
                setResultsToQueryHandoffPending(false)
            }
            refreshDebugFocusSurface()
        }
        #if DEBUG
            if didInstall, attemptKind == .requestedFocus {
                WorkspaceSearchKeyboardSmokeProbe.recordRequestedFocusAttempt(
                    requestID: requestID
                )
            }
        #endif
    }
}

private extension NSWindow {
    /// The hosted keyboard smoke mounts only the Search sidebar. In the real app, an editor
    /// text view is already present and navigation must be observed claiming it before results
    /// focus is restored; without an editor surface there is no later responder handoff to wait for.
    var containsMarkdownEditor: Bool {
        func containsEditor(_ root: NSView?) -> Bool {
            guard let root else { return false }
            if root.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier {
                return true
            }
            return root.subviews.contains(where: containsEditor)
        }

        return containsEditor(contentView)
    }

    var isMarkdownEditorFirstResponder: Bool {
        guard var view = firstResponder as? NSView else { return false }
        while true {
            if view.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier {
                return true
            }
            guard let parent = view.superview else { return false }
            view = parent
        }
    }
}

@MainActor
private final class WorkspaceSearchFocusAttemptController: ObservableObject {
    enum AttemptKind: Equatable {
        case requestedFocus
        case forcedHandoff
    }

    private var task: Task<Void, Never>?
    private var kind: AttemptKind?
    private var token: UInt64?
    private var installationSequence: UInt64 = 0
    private var activeInstallation: UInt64?

    @discardableResult
    func replace(
        kind: AttemptKind? = nil,
        token: UInt64? = nil,
        operation: @escaping @MainActor () async -> Void
    ) -> Bool {
        if kind != nil, self.kind == kind, self.token == token, task != nil {
            return false
        }
        task?.cancel()
        self.kind = kind
        self.token = token
        installationSequence &+= 1
        let installation = installationSequence
        activeInstallation = installation
        task = Task { @MainActor in
            await operation()
            finish(installation: installation)
        }
        return true
    }

    func cancel(kind expectedKind: AttemptKind? = nil) {
        if let expectedKind, kind != expectedKind {
            return
        }
        task?.cancel()
        task = nil
        kind = nil
        token = nil
        activeInstallation = nil
    }

    private func finish(installation: UInt64) {
        guard activeInstallation == installation else { return }
        task = nil
        kind = nil
        token = nil
        activeInstallation = nil
    }

    deinit {
        task?.cancel()
    }
}

private struct SearchQueryMagnifierIcon: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let palette = ASCIIFrostPalette.resolve(
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency,
            increaseContrast: colorSchemeContrast == .increased
        )
        Image(systemName: "magnifyingglass")
            .foregroundStyle(
                appTheme.usesASCIIChrome ? AnyShapeStyle(palette.accentPrimary) : AnyShapeStyle(.secondary)
            )
            .accessibilityHidden(true)
    }
}

private struct SearchQueryCapsuleBackground: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        if appTheme.usesASCIIChrome {
            let palette = ASCIIFrostPalette.resolve(
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                increaseContrast: colorSchemeContrast == .increased
            )
            Capsule()
                .fill(palette.controlSurface)
                .overlay {
                    Capsule().strokeBorder(palette.borderGradient, lineWidth: 1)
                }
        } else {
            Capsule().fill(.quaternary)
        }
    }
}
