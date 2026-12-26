import AppKit
import EditorKit
import MarkdownCore
import SwiftUI

struct WorkspaceSearchSidebar: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var windowKeyState = WindowKeyStateTracker()
    @StateObject private var focusAttemptController = WorkspaceSearchFocusAttemptController()
    @StateObject private var resultsFocusRestorationController = WorkspaceSearchFocusAttemptController()
    @StateObject private var resultsKeyRouter = WorkspaceSearchKeyRouterController()
    @State private var selectedResultRowID: WorkspaceSearchResultRowID?
    @State private var isResultsFocused = false
    @State private var isResultsRoutingReady = false
    @State private var resultsFocusIntentToken: UInt64 = 0
    @State private var resultsFocusLifecycleEpoch: UInt64 = 0
    @State private var isResultsToQueryHandoffPending = false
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
                queryGeneration: appState.windowState.workspaceSearchState.queryGeneration,
                selectedRowID: resultsSelectionBinding,
                isResultsFocused: $isResultsFocused,
                keyRouter: resultsKeyRouter,
                onActivateRow: { [appState] rowID in
                    guard let lookup = WorkspaceSearchResultsPresenter.activationLookup(
                        rowID: rowID, searchState: appState.windowState.workspaceSearchState
                    ) else { return false }
                    return appState.activateWorkspaceSearchResult(
                        context: lookup.context, fileResult: lookup.fileResult, match: lookup.match
                    )
                },
                onRetrySearch: { [appState] in
                    if appState.windowState.workspaceSearchState.activeQuery != nil {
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
        .onChange(of: appState.windowState.workspaceSearchState.queryGeneration) { _, _ in
            resetSelectionForNewQuery()
        }
        .onChange(of: isResultsFocused) { _, _ in
            publishKeyboardSmokeProbe()
            Task { @MainActor in refreshDebugFocusSurface() }
        }
        .onChange(of: selectedResultRowID) { _, _ in publishKeyboardSmokeProbe() }
        .onChange(of: appState.windowState.workspaceSearchState) { _, _ in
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
            searchState: appState.windowState.workspaceSearchState,
            queryText: appState.windowState.workspaceSearchUI.queryText,
            canUseWorkspaceSearch: appState.canUseWorkspaceSearch,
            isWorkspaceSearchReady: appState.isWorkspaceSearchReady
        )
        guard presentationMemoInputs != inputs else { return }
        presentationMemoInputs = inputs
        presentationMemoValue = WorkspaceSearchResultsPresenter.make(inputs, sections: sectionsCache)
    }
}

private extension WorkspaceSearchSidebar {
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

    func moveDownFromQueryField() {
        refreshResultsPresentationMemo()
        let ordered = WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentationMemoValue)
        guard !ordered.isEmpty else { return }
        focusAttemptController.cancel()
        setResultsToQueryHandoffPending(false)
        windowKeyState.window?.makeFirstResponder(nil)
        selectedResultRowID = WorkspaceSearchSelectionNavigation.reduce(
            selection: selectedResultRowID, action: .selectFirst,
            orderedIDs: ordered, queryGeneration: appState.windowState.workspaceSearchState.queryGeneration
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
            queryGeneration: appState.windowState.workspaceSearchState.queryGeneration
        )
        if resolved != selectedResultRowID {
            selectedResultRowID = resolved
            publishKeyboardSmokeProbe()
        }
    }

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

    func restoreResultsFocusAfterActivation(_ didActivate: Bool) {
        setResultsToQueryHandoffPending(false)
        #if DEBUG
            debugActivationSequence &+= 1
            debugActivationState = didActivate ? "restoring" : "rejected"
        #endif
        focusAttemptController.cancel()
        resultsFocusIntentToken &+= 1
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
