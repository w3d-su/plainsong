import AppKit
import EditorKit
import MarkdownCore
import SwiftUI
import WorkspaceKit

@MainActor final class SearchSidebarRuntime: ObservableObject {
    let focusAttempt = WorkspaceSearchFocusAttemptController(), restoration = WorkspaceSearchFocusAttemptController()
    let sectionsCache = WorkspaceSearchResultSectionsCache()
    var memoInputs: WorkspaceSearchResultsPresentationInputs?
    var isResultsRoutingReady = false, isHandoffPending = false, intentToken: UInt64 = 0, lifecycleEpoch: UInt64 = 0
}

#if DEBUG
    struct SearchSidebarDebugState {
        var focusSurface = "unknown", reducerEvent = "none", activationState = "idle", escapeState = "idle"
        var reducerSequence: UInt64 = 0, activationSequence: UInt64 = 0
    }
#endif

enum SearchDebugEvent {
    case publish(resultsFocused: Bool), handoffPending(Bool), handoffCancel, handoffCancelCheck
    case reducer(WorkspaceSearchSelectionAction), requestedAttempt(UInt64)
    case escape(String), activation(String, bump: Bool), focusSurface
}

struct WorkspaceSearchSidebar: View {
    @EnvironmentObject var appState: AppState
    @StateObject var windowKeyState = WindowKeyStateTracker()
    @StateObject var rt = SearchSidebarRuntime()
    @StateObject var resultsKeyRouter = WorkspaceSearchKeyRouterController()
    @State var selectedResultRowID: WorkspaceSearchResultRowID?
    @State var isResultsFocused = false
    @State var presentation = WorkspaceSearchResultsPresentation.empty
    #if DEBUG
        @State var dbg = SearchSidebarDebugState()
    #endif

    init() {}

    var body: some View {
        let app = appState, ui = app.windowState.workspaceSearchUI, acc = WorkspaceSearchAccessibility.self
        let queryB = Binding(get: { app.windowState.workspaceSearchUI.queryText },
                             set: { app.updateWorkspaceSearchQueryText($0) })
        let caseB = Binding(get: { app.windowState.workspaceSearchUI.matchCase },
                            set: { app.setWorkspaceSearchMatchCase($0) })
        let wordB = Binding(get: { app.windowState.workspaceSearchUI.wholeWord },
                            set: { app.setWorkspaceSearchWholeWord($0) })
        let keyState = windowKeyState
        let probeBox = NSViewBox(make: WindowAttachmentProbeView.init, update: { [weak keyState] vw in
            vw.notifiesOnLayout = true
            vw.onWindowChange = { [weak keyState] win in
                Task { @MainActor in
                    keyState?.attach(to: win); keyState?.refreshBoundSearchFieldIfNeeded()
                }
            }
            if let win = vw.window { keyState?.attach(to: win) }
        })
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    WorkspaceSearchQueryField(
                        text: queryB, windowKeyState: windowKeyState, isEnabled: app.canUseWorkspaceSearch,
                        onMoveDownToResults: moveDownFromQueryField, onEscapeToEditor: escapeToEditor,
                        onFocusTraversal: cancelHandoffForTraversal
                    ).frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                    if !ui.queryText.isEmpty {
                        Button { app.updateWorkspaceSearchQueryText("") } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }.padding(.horizontal, 10).padding(.vertical, 5).background(Capsule().fill(.quaternary))
                HStack(spacing: 6) {
                    Toggle(isOn: caseB) { Text("Aa").font(.system(.callout, design: .rounded).weight(.semibold)) }
                        .toggleStyle(.button).help("Match Case (off = smart case)").accessibilityLabel("Match Case")
                        .accessibilityIdentifier(acc.matchCase).disabled(!app.canUseWorkspaceSearch)
                    Toggle(isOn: wordB) { Text("Whole Word").font(.callout) }.toggleStyle(.button)
                        .help("Match whole words only").accessibilityLabel("Whole Word")
                        .accessibilityIdentifier(acc.wholeWord).disabled(!app.canUseWorkspaceSearch)
                }
            }.padding(.horizontal, 10).padding(.vertical, 8)
            resultsList.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(probeBox)
            .onAppear { refreshPresentation(); scheduleFocusAttempt(); publishProbe() }
            .task(id: ui.focusRequestID) { await Task.yield(); scheduleFocusAttempt() }
            .onDisappear {
                rt.lifecycleEpoch &+= 1; rt.intentToken &+= 1; setHandoffPending(false)
                rt.isResultsRoutingReady = false; rt.focusAttempt.cancel(); rt.restoration.cancel()
            }
            .onChange(of: ui.focusRequestID) { _, _ in
                setHandoffPending(false); lowerResultsFocus(); scheduleFocusAttempt()
            }
            .onChange(of: [
                windowKeyState.keyEpoch, windowKeyState.searchFieldMountEpoch,
                app.windowState.workspaceSearchFocusKeyEpoch,
            ]) { _, _ in scheduleFocusAttempt() }
            .onChange(of: app.windowState.workspaceSearchState.queryGeneration) { _, _ in resetSelectionForNewQuery() }
            .onChange(of: isResultsFocused) { _, _ in publishProbe(); Task { @MainActor in emitDebug(.focusSurface) } }
            .onChange(of: selectedResultRowID) { _, _ in publishProbe() }
            .onChange(of: app.windowState.workspaceSearchState) { _, _ in
                refreshPresentation()
                let resolved = WorkspaceSearchSelectionNavigation.resolvedSelection(
                    selectedResultRowID, orderedIDs: WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentation),
                    queryGeneration: app.windowState.workspaceSearchState.queryGeneration
                )
                if resolved != selectedResultRowID { selectedResultRowID = resolved; publishProbe() }
            }
            .onChange(of: ui.queryText) { _, val in
                if val.isEmpty { resetSelectionForNewQuery() } else { refreshPresentation() }
            }
            .onChange(of: [app.canUseWorkspaceSearch, app.isWorkspaceSearchReady]) { _, _ in refreshPresentation() }
        #if DEBUG
            .overlay(alignment: .topLeading) {
                let pfx = "plainsong.debug.workspaceSearch."
                let items = [
                    ("\(pfx)focusSurface", "Workspace search focus \(dbg.focusSurface)"),
                    ("\(pfx)reducerEvent", "Workspace search reducer \(dbg.reducerSequence) \(dbg.reducerEvent)"),
                    ("\(pfx)activation",
                     "Workspace search activation \(dbg.activationSequence) \(dbg.activationState)"),
                    ("\(pfx)escape", "Workspace search escape \(dbg.escapeState)"),
                ]
                ZStack {
                    ForEach(items, id: \.0) { id, text in
                        Text(text).accessibilityElement(children: .ignore).accessibilityIdentifier(id)
                            .accessibilityLabel(text)
                    }
                }.font(.system(size: 1)).frame(width: 1, height: 1).opacity(0.001).allowsHitTesting(false)
            }
        #endif
    }
}

extension WorkspaceSearchSidebar {
    // swiftlint:disable:next cyclomatic_complexity
    func emitDebug(_ event: SearchDebugEvent) {
        #if DEBUG
            let probe = WorkspaceSearchKeyboardSmokeProbe.self
            switch event {
            case let .publish(focused):
                probe.selectedRowID = selectedResultRowID; probe.isResultsFocused = focused; probe.epoch &+= 1
            case let .handoffPending(flag): probe.isResultsToQueryHandoffPending = flag; probe.epoch &+= 1
            case .handoffCancel: probe.handoffCancellationSequence &+= 1; probe.epoch &+= 1
            case .handoffCancelCheck: probe.handoffCancellationCheckSequence &+= 1; probe.epoch &+= 1
            case let .reducer(act):
                dbg.reducerSequence &+= 1; dbg.reducerEvent = "\(act)"
                probe.reducerSequence &+= 1; probe.lastReducerAction = act; probe.epoch &+= 1
            case let .requestedAttempt(id):
                probe.requestedFocusAttemptSequence &+= 1; probe.requestedFocusAttemptRequestID = id; probe.epoch &+= 1
            case let .escape(state): dbg.escapeState = state
            case let .activation(state, bump): if bump { dbg.activationSequence &+= 1 }; dbg.activationState = state
            case .focusSurface:
                if resultsKeyRouter.isFirstResponder, rt.isResultsRoutingReady {
                    dbg.focusSurface = "results"
                } else if let win = windowKeyState.window, WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                    in: win, expectedField: windowKeyState.resolvedSearchField()
                ) { dbg.focusSurface = "query" } else { dbg.focusSurface = "other" }
            }
        #endif
    }

    func publishProbe() {
        emitDebug(.publish(resultsFocused: resultsKeyRouter.isFirstResponder && rt.isResultsRoutingReady))
    }

    func setHandoffPending(_ flag: Bool) {
        rt.isHandoffPending = flag; emitDebug(.handoffPending(flag))
    }

    func lowerResultsFocus() {
        rt.intentToken &+= 1; rt.isResultsRoutingReady = false; isResultsFocused = false; publishProbe()
    }

    func resetSelectionForNewQuery() {
        emitDebug(.handoffCancelCheck)
        if rt.isHandoffPending {
            rt.focusAttempt.cancel(kind: .forcedHandoff); setHandoffPending(false); emitDebug(.handoffCancel)
        }
        selectedResultRowID = nil; lowerResultsFocus(); refreshPresentation()
    }

    func refreshPresentation() {
        let inputs = WorkspaceSearchResultsPresentationInputs(
            searchState: appState.windowState.workspaceSearchState,
            queryText: appState.windowState.workspaceSearchUI.queryText,
            canUseWorkspaceSearch: appState.canUseWorkspaceSearch,
            isWorkspaceSearchReady: appState.isWorkspaceSearchReady
        )
        guard rt.memoInputs != inputs else { return }
        rt.memoInputs = inputs; presentation = WorkspaceSearchResultsPresenter.make(inputs, sections: rt.sectionsCache)
    }

    func moveDownFromQueryField() {
        refreshPresentation(); let ordered = WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentation)
        guard !ordered.isEmpty else { return }
        rt.focusAttempt.cancel(); setHandoffPending(false); windowKeyState.window?.makeFirstResponder(nil)
        selectedResultRowID = WorkspaceSearchSelectionNavigation.reduce(
            selection: selectedResultRowID, action: .selectFirst,
            orderedIDs: ordered, queryGeneration: appState.windowState.workspaceSearchState.queryGeneration
        )
        emitDebug(.reducer(.selectFirst)); rt.intentToken &+= 1; let token = rt.intentToken
        rt.isResultsRoutingReady = false; isResultsFocused = true; publishProbe()
        Task { @MainActor in
            guard rt.intentToken == token else { return }; await Task.yield()
            guard rt.intentToken == token, resultsKeyRouter.requestFocus() else { return }
            rt.isResultsRoutingReady = true; publishProbe(); emitDebug(.focusSurface)
        }
    }

    func escapeToEditor() {
        rt.focusAttempt.cancel(); rt.restoration.cancel(); setHandoffPending(false); lowerResultsFocus()
        emitDebug(.escape("editor")); appState.requestEditorFocus()
    }

    func cancelHandoffForTraversal() {
        appState.supersedeWorkspaceSearchFocusRequest(appState.windowState.workspaceSearchUI.focusRequestID)
        rt.focusAttempt.cancel()
        if rt.isHandoffPending { setHandoffPending(false); emitDebug(.handoffCancel) }
        lowerResultsFocus()
    }

    func scheduleFocusAttempt(forceQueryField: Bool = false) {
        let tracker = windowKeyState, app = appState, ui = app.windowState.workspaceSearchUI, reqID = ui.focusRequestID
        if !forceQueryField, !WorkspaceSearchFocusArbitration.shouldApplyFocus(
            requestID: reqID, appliedID: ui.focusAppliedID, supersededID: ui.focusSupersededID, isKeyWindow: true
        ) { rt.focusAttempt.cancel(kind: .requestedFocus); return }
        let handoffToken = rt.intentToken
        let kind: WorkspaceSearchFocusAttemptController.AttemptKind = forceQueryField ? .forcedHandoff : .requestedFocus
        let installed = rt.focusAttempt.replace(kind: kind, token: forceQueryField ? handoffToken : reqID) {
            await runFocusAttempt(appState: app, tracker: tracker, attemptID: reqID, force: forceQueryField)
            if forceQueryField, rt.intentToken == handoffToken { setHandoffPending(false) }; emitDebug(.focusSurface)
        }
        if installed, kind == .requestedFocus { emitDebug(.requestedAttempt(reqID)) }
    }

    private func runFocusAttempt(
        appState: AppState, tracker: WindowKeyStateTracker, attemptID: UInt64, force: Bool
    ) async {
        let isPending: () -> Bool = {
            let ui = appState.windowState.workspaceSearchUI
            return ui.focusRequestID == attemptID && WorkspaceSearchFocusArbitration.shouldApplyFocus(
                requestID: attemptID, appliedID: ui.focusAppliedID, supersededID: ui.focusSupersededID,
                isKeyWindow: true
            )
        }
        var streak = 0
        await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
            guard appState.isWorkspaceSearchFocusKeyWindow(tracker.window) else { streak = 0; return .retry }
            if !force, !isPending() { return .done }
            tracker.refreshBoundSearchFieldIfNeeded()
            guard let win = tracker.window else { streak = 0; return .retry }
            let field = tracker.resolvedSearchField()
            if !WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(in: win, expectedField: field),
               let target = field ?? WorkspaceSearchFieldFocus.findSearchTextField(in: win.contentView),
               WorkspaceSearchFieldFocus.matchesSearchField(target),
               appState.isWorkspaceSearchFocusKeyWindow(tracker.window)
            { win.makeFirstResponder(nil); _ = win.makeFirstResponder(target) }
            guard WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                in: win, expectedField: tracker.resolvedSearchField()
            ), appState.isWorkspaceSearchFocusKeyWindow(tracker.window) else { streak = 0; return .retry }
            if force { streak += 1; return streak >= 3 ? .done : .retry }
            if isPending() { appState.markWorkspaceSearchFocusApplied(attemptID) }; return .done
        }
    }
}
