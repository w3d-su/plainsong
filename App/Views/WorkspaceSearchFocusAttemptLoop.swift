import AppKit
import EditorKit
import SwiftUI

/// Request-scoped focus settlement for the owned Search `NSTextField` built on
/// `AppKitFocusCoordinator`, plus the view-local cancelable controller and window probes.
@MainActor
enum WorkspaceSearchFocusAttemptLoop {
    static func isLiveKeyWindow(appState: AppState, tracker: WindowKeyStateTracker) -> Bool {
        appState.isWorkspaceSearchFocusKeyWindow(tracker.window)
    }

    static func run(
        appState: AppState,
        tracker: WindowKeyStateTracker,
        attemptID: UInt64,
        force: Bool
    ) async {
        if force {
            var confirmations = 0
            await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
                guard isLiveKeyWindow(appState: appState, tracker: tracker) else {
                    confirmations = 0
                    return .retry
                }
                tracker.refreshBoundSearchFieldIfNeeded()
                if let window = tracker.window,
                   isLiveKeyWindow(appState: appState, tracker: tracker),
                   !WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                       in: window, expectedField: tracker.resolvedSearchField()
                   )
                {
                    WorkspaceSearchFieldFocus.makeSearchFieldFirstResponder(
                        in: window, preferredField: tracker.resolvedSearchField()
                    )
                }
                if let window = tracker.window,
                   WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                       in: window, expectedField: tracker.resolvedSearchField()
                   )
                {
                    confirmations += 1
                    return confirmations >= 3 ? .done : .retry
                }
                confirmations = 0
                return .retry
            }
        } else {
            await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
                guard isLiveKeyWindow(appState: appState, tracker: tracker) else { return .retry }
                guard appState.windowState.workspaceSearchUI.focusRequestID == attemptID,
                      WorkspaceSearchFocusArbitration.shouldApplyFocus(
                          requestID: attemptID,
                          appliedID: appState.windowState.workspaceSearchUI.focusAppliedID,
                          supersededID: appState.windowState.workspaceSearchUI.focusSupersededID,
                          isKeyWindow: true
                      )
                else { return .done }
                tracker.refreshBoundSearchFieldIfNeeded()
                return confirmAndMarkFocusIfNeeded(appState: appState, tracker: tracker, attemptID: attemptID)
                    ? .done : .retry
            }
        }
    }

    /// Returns `true` when the global applied receipt was advanced for `attemptID`.
    @discardableResult
    static func confirmAndMarkFocusIfNeeded(
        appState: AppState,
        tracker: WindowKeyStateTracker,
        attemptID: UInt64
    ) -> Bool {
        guard isLiveKeyWindow(appState: appState, tracker: tracker),
              appState.windowState.workspaceSearchUI.focusRequestID == attemptID,
              WorkspaceSearchFocusArbitration.shouldApplyFocus(
                  requestID: attemptID,
                  appliedID: appState.windowState.workspaceSearchUI.focusAppliedID,
                  supersededID: appState.windowState.workspaceSearchUI.focusSupersededID,
                  isKeyWindow: true
              ),
              let window = tracker.window
        else { return false }

        let searchField = tracker.resolvedSearchField()
        if !WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(in: window, expectedField: searchField) {
            guard isLiveKeyWindow(appState: appState, tracker: tracker),
                  WorkspaceSearchFieldFocus.makeSearchFieldFirstResponder(in: window, preferredField: searchField),
                  WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                      in: window, expectedField: tracker.resolvedSearchField()
                  )
            else { return false }
        }
        guard isLiveKeyWindow(appState: appState, tracker: tracker) else { return false }
        appState.markWorkspaceSearchFocusApplied(attemptID)
        return true
    }

    // swiftlint:disable:next cyclomatic_complexity
    static func restoreResultsAfterActivation(
        tracker: WindowKeyStateTracker,
        keyRouter: WorkspaceSearchKeyRouterController,
        isCurrent: @escaping @MainActor () -> Bool,
        onClaimResultsFocus: @escaping @MainActor () -> Void
    ) async -> Bool {
        guard isCurrent() else { return false }
        if tracker.window?.containsMarkdownEditor != true {
            await Task.yield()
            guard isCurrent() else { return false }
            onClaimResultsFocus()
            return keyRouter.requestFocus()
        }
        var sawEditor = false
        await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
            guard isCurrent() else { return .done }
            if tracker.window?.isMarkdownEditorFirstResponder == true {
                sawEditor = true
                return .done
            }
            return .retry
        }
        guard sawEditor else { return false }
        await Task.yield()
        guard isCurrent(), tracker.window?.isMarkdownEditorFirstResponder == true else { return false }
        onClaimResultsFocus()
        guard keyRouter.requestFocus() else { return false }
        var confirmations = 0
        var confirmed = false
        await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
            guard isCurrent() else { return .done }
            if keyRouter.isFirstResponder {
                confirmations += 1
                if confirmations >= 2 {
                    confirmed = true
                    return .done
                }
            } else {
                confirmations = 0
            }
            return .retry
        }
        return confirmed
    }
}

@MainActor
final class WorkspaceSearchFocusAttemptController: ObservableObject {
    enum AttemptKind: Equatable { case requestedFocus, forcedHandoff }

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
        if kind != nil, self.kind == kind, self.token == token, task != nil { return false }
        task?.cancel()
        self.kind = kind
        self.token = token
        installationSequence &+= 1
        let installation = installationSequence
        activeInstallation = installation
        task = Task { @MainActor in
            await operation()
            if activeInstallation == installation {
                task = nil
                self.kind = nil
                self.token = nil
                activeInstallation = nil
            }
        }
        return true
    }

    func cancel(kind expectedKind: AttemptKind? = nil) {
        if let expectedKind, kind != expectedKind { return }
        task?.cancel()
        task = nil
        kind = nil
        token = nil
        activeInstallation = nil
    }

    deinit { task?.cancel() }
}

extension NSWindow {
    /// The hosted keyboard smoke mounts only the Search sidebar. In the real app, an editor
    /// text view is already present and navigation must be observed claiming it before results
    /// focus is restored; without an editor surface there is no later responder handoff to wait for.
    var containsMarkdownEditor: Bool {
        func walk(_ root: NSView?) -> Bool {
            guard let root else { return false }
            return root.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
                || root.subviews.contains(where: walk)
        }
        return walk(contentView)
    }

    var isMarkdownEditorFirstResponder: Bool {
        var view = firstResponder as? NSView
        while let current = view {
            if current.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier { return true }
            view = current.superview
        }
        return false
    }
}

struct WorkspaceSearchQueryHeader: View {
    @Binding var queryText: String
    @Binding var matchCase: Bool
    @Binding var wholeWord: Bool
    @ObservedObject var windowKeyState: WindowKeyStateTracker
    let isEnabled: Bool
    let onMoveDownToResults: () -> Void
    let onEscapeToEditor: () -> Void
    let onFocusTraversal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                WorkspaceSearchQueryField(
                    text: $queryText,
                    windowKeyState: windowKeyState,
                    isEnabled: isEnabled,
                    onMoveDownToResults: onMoveDownToResults,
                    onEscapeToEditor: onEscapeToEditor,
                    onFocusTraversal: onFocusTraversal
                )
                .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                if !queryText.isEmpty {
                    Button { queryText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(.quaternary))

            HStack(spacing: 6) {
                Toggle(isOn: $matchCase) { Text("Aa").font(.system(.callout, design: .rounded).weight(.semibold)) }
                    .toggleStyle(.button)
                    .help("Match Case (off = smart case)")
                    .accessibilityLabel("Match Case")
                    .accessibilityIdentifier(WorkspaceSearchAccessibility.matchCase)
                    .disabled(!isEnabled)

                Toggle(isOn: $wholeWord) { Text("Whole Word").font(.callout) }
                    .toggleStyle(.button)
                    .help("Match whole words only")
                    .accessibilityLabel("Whole Word")
                    .accessibilityIdentifier(WorkspaceSearchAccessibility.wholeWord)
                    .disabled(!isEnabled)
            }
        }
    }
}

#if DEBUG
    struct WorkspaceSearchDebugOverlay: View {
        let focusSurface: String
        let reducerSequence: UInt64
        let reducerEvent: String
        let activationSequence: UInt64
        let activationState: String
        let escapeState: String

        var body: some View {
            ZStack {
                probe("Workspace search focus \(focusSurface)", id: "plainsong.debug.workspaceSearch.focusSurface")
                probe(
                    "Workspace search reducer \(reducerSequence) \(reducerEvent)",
                    id: "plainsong.debug.workspaceSearch.reducerEvent"
                )
                probe(
                    "Workspace search activation \(activationSequence) \(activationState)",
                    id: "plainsong.debug.workspaceSearch.activation"
                )
                probe("Workspace search escape \(escapeState)", id: "plainsong.debug.workspaceSearch.escape")
            }
            .font(.system(size: 1))
            .frame(width: 1, height: 1)
            .opacity(0.001)
            .allowsHitTesting(false)
        }

        private func probe(_ text: String, id: String) -> some View {
            Text(text).accessibilityElement(children: .ignore).accessibilityIdentifier(id).accessibilityLabel(text)
        }
    }
#endif
