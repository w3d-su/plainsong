import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

/// One Files list's deferred selection open (R22).
///
/// `List(selection:)` applies arrow-key and click selection through NavigationAuthority
/// inside its own view update, so the binding setter must not synchronously publish
/// through `AppState` ("Publishing changes from within view updates"). The setter records
/// the pick here and opens it on the next main-actor turn.
///
/// Held in `@State` as a reference type: mutating these properties must not trigger a
/// SwiftUI update, so they are plain `var`s, not published.
@MainActor
final class FilesSelectionDeferral {
    /// The newest pick not yet applied to `AppState`; the List binding reads it so the
    /// next arrow press advances from the just-chosen row before the deferred open runs.
    var pendingID: WorkspaceFileNode.ID?
    /// Total picks handed to the deferral. `applied` tracks the newest pick that ran.
    var issued = 0
    var applied = 0
    private var openTask: Task<Void, Never>?
    private weak var pickWindow: NSWindow?
    private weak var pickResponder: NSResponder?
    private weak var pickEvent: NSEvent?
    private var requestsEditorFocus = false
    private static let retryAttemptLimit = 200

    #if DEBUG
        /// Latest deferral used for a pick. Xcode 16.4 eagerly creates @State initial values
        /// on every parent body run, so registering in init can point to a throwaway.
        weak static var latestDebugInstance: FilesSelectionDeferral?
        /// Hosted-test override for the number of lagged-capture retries.
        static var debugRetryAttemptLimit: Int?
        /// Holds or observes the real background read in regression tests.
        var beforeFileRead: (@Sendable () -> Void)?
        /// Every preparation/commit attempt: (picked node, whether it landed).
        private(set) var openAttempts: [(id: WorkspaceFileNode.ID, landed: Bool)] = []
    #endif

    /// Open `nodeID` on the next main-actor turn.
    ///
    /// The one-turn delay lands inside a workspace-reload window often enough to matter
    /// (measured 4/5 runs, 29b): the selection is refused while the installed capture
    /// generation lags the workspace generation, and the pick would be dropped. Retry only
    /// while the refusal is that lag, or when the prepared read went stale before its commit.
    /// A missing or non-Markdown node, or any other refusal, ends the loop immediately, as
    /// does a newer issued pick, the shown document or workspace root changing under the
    /// pick, or cancellation.
    ///
    /// `pickWindow` is the window the pick was made in; its first responder is remembered
    /// at pick time and editor focus is requested only if it is still the same when an
    /// attempt lands — a user who moved on while the pick retried keeps their focus.
    /// A nil window keeps the previous always-request behaviour.
    ///
    /// `onDroppedPick` runs only when this pick is still the newest and never landed: the
    /// view forces the List's selection back to the tree's selection so the dropped row is
    /// not left highlighted.
    func open(
        id nodeID: WorkspaceFileNode.ID,
        requestingEditorFocus: Bool,
        pickWindow: NSWindow?,
        pickEvent: NSEvent? = nil,
        appState: AppState,
        onDroppedPick: @escaping @MainActor () -> Void
    ) {
        #if DEBUG
            Self.latestDebugInstance = self
        #endif
        openTask?.cancel()
        issued += 1
        let sequence = issued
        pendingID = nodeID
        self.pickWindow = pickWindow
        pickResponder = pickWindow?.firstResponder
        self.pickEvent = pickEvent
        requestsEditorFocus = requestingEditorFocus
        let pickedDocument = appState.shownSession
        let pickedRoot = appState.workspaceRootURL
        openTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await runOpenLoop(
                nodeID: nodeID, sequence: sequence, pickedDocument: pickedDocument,
                pickedRoot: pickedRoot, appState: appState, onDroppedPick: onDroppedPick
            )
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func runOpenLoop(
        nodeID: WorkspaceFileNode.ID, sequence: Int, pickedDocument: DocumentSession,
        pickedRoot: URL?, appState: AppState, onDroppedPick: @escaping @MainActor () -> Void
    ) async {
        guard !Task.isCancelled, sequence == issued else { return }
        applied = sequence
        var landed = false
        #if DEBUG
            let attemptLimit = Self.debugRetryAttemptLimit ?? Self.retryAttemptLimit
        #else
            let attemptLimit = Self.retryAttemptLimit
        #endif
        for _ in 0 ..< attemptLimit {
            guard isPickStillCurrent(sequence: sequence, document: pickedDocument, root: pickedRoot, appState: appState)
            else { break }
            let generation = appState.workspaceRootContext.workspaceGeneration
            let outcome = await attemptNodeSelection(
                nodeID: nodeID, sequence: sequence, generation: generation,
                pickedDocument: pickedDocument, pickedRoot: pickedRoot, appState: appState
            )
            landed = outcome.landed
            if landed || !outcome.shouldRetry { break }
            let pickable = appState.workspaceTree?.node(id: nodeID)?.isEditableMarkdown == true
            let captureChanged = generation != appState.workspaceRootContext.workspaceGeneration
                || appState.workspaceRootContext.workspaceInstalledCaptureGeneration
                != appState.workspaceRootContext.workspaceGeneration
            guard pickable, captureChanged || outcome.needsFreshRead else { break }
            do { try await Task.sleep(nanoseconds: 25_000_000) } catch { break }
        }
        guard sequence == issued, !Task.isCancelled else { return }
        openTask = nil
        pendingID = nil
        clearPickFocus()
        if !landed { onDroppedPick() }
    }

    private struct AttemptOutcome {
        let landed: Bool
        let needsFreshRead: Bool
        let shouldRetry: Bool
    }

    // swiftlint:disable:next function_parameter_count
    private func attemptNodeSelection(
        nodeID: WorkspaceFileNode.ID, sequence: Int, generation: UInt64,
        pickedDocument: DocumentSession, pickedRoot: URL?, appState: AppState
    ) async -> AttemptOutcome {
        do {
            #if DEBUG
                let beforeRead = beforeFileRead
            #else
                let beforeRead: (@Sendable () -> Void)? = nil
            #endif
            let prepared = try await appState.prepareWorkspaceNodeSelection(id: nodeID, beforeRead: beforeRead)
            guard isPickStillCurrent(sequence: sequence, document: pickedDocument, root: pickedRoot, appState: appState)
            else { return AttemptOutcome(landed: false, needsFreshRead: false, shouldRetry: false) }
            var landed = false
            var needsFreshRead = false
            if let prepared {
                let responderUnchanged = pickWindow.map { $0.firstResponder === pickResponder } ?? true
                landed = try appState.commitWorkspaceNodeSelection(
                    prepared, requestingEditorFocus: requestsEditorFocus && responderUnchanged
                )
                needsFreshRead = !landed
            }
            #if DEBUG
                openAttempts.append((id: nodeID, landed: landed))
            #endif
            return AttemptOutcome(landed: landed, needsFreshRead: needsFreshRead, shouldRetry: true)
        } catch is CancellationError {
            return AttemptOutcome(landed: false, needsFreshRead: false, shouldRetry: false)
        } catch {
            guard isPickStillCurrent(sequence: sequence, document: pickedDocument, root: pickedRoot, appState: appState)
            else { return AttemptOutcome(landed: false, needsFreshRead: false, shouldRetry: false) }
            if generation == appState.workspaceRootContext.workspaceGeneration {
                appState.present(error, title: "Could Not Open File")
                #if DEBUG
                    openAttempts.append((id: nodeID, landed: false))
                #endif
                return AttemptOutcome(landed: false, needsFreshRead: false, shouldRetry: false)
            }
            #if DEBUG
                openAttempts.append((id: nodeID, landed: false))
            #endif
            return AttemptOutcome(landed: false, needsFreshRead: false, shouldRetry: true)
        }
    }

    private func isPickStillCurrent(
        sequence: Int, document: DocumentSession, root: URL?, appState: AppState
    ) -> Bool {
        !Task.isCancelled && sequence == issued
            && appState.shownSession === document && appState.workspaceRootURL == root
    }

    /// The filename tap can run before native List selection finishes acquiring its
    /// responder. Let a duplicate report from that exact mouse event settle the
    /// snapshot, without starting a second read or accepting a later focus change.
    func reaffirmPendingMousePick(id: WorkspaceFileNode.ID, window: NSWindow?, event: NSEvent?) {
        guard pendingID == id, requestsEditorFocus, pickWindow === window,
              let event, event === pickEvent,
              [.leftMouseDown, .leftMouseUp].contains(event.type)
        else { return }
        pickResponder = window?.firstResponder
    }

    private func clearPickFocus() {
        pickWindow = nil
        pickResponder = nil
        pickEvent = nil
        requestsEditorFocus = false
    }

    /// Stop the pending open and forget its row (the view is gone; nothing reverts).
    func cancelPendingOpen() {
        openTask?.cancel()
        issued += 1
        openTask = nil
        pendingID = nil
        clearPickFocus()
    }
}
