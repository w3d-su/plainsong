import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
final class FilesSelectionDeferral {
    var pendingID: WorkspaceFileNode.ID?
    var issued = 0
    var applied = 0
    private var openTask: Task<Void, Never>?
    private weak var pickWindow: NSWindow?
    private weak var pickResponder: NSResponder?
    private weak var pickEvent: NSEvent?
    private var requestsEditorFocus = false
    private static let retryAttemptLimit = 200

    #if DEBUG
        weak static var latestDebugInstance: FilesSelectionDeferral?
        static var debugRetryAttemptLimit: Int?
        var beforeFileRead: (@Sendable () -> Void)?
        private(set) var openAttempts: [(id: WorkspaceFileNode.ID, landed: Bool)] = []
    #endif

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

    func cancelPendingOpen() {
        openTask?.cancel()
        issued += 1
        openTask = nil
        pendingID = nil
        clearPickFocus()
    }
}
