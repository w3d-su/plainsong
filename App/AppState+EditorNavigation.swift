import EditorKit
import Foundation
import MarkdownCore

@MainActor
extension AppState {
    var editorNavigationGeneration: UInt64 {
        get { windowState.editorNavigationChannel.generation }
        set { windowState.editorNavigationChannel.generation = newValue }
    }

    /// Search query/reload invalidation is scoped to the last workspace-search publication.
    /// Document/text lifecycle and explicit search activation still use the general cancel.
    func cancelPendingWorkspaceSearchNavigationIfNeeded(file: StaticString = #fileID, line: UInt = #line) {
        guard case let .navigate(req)? = windowState.editorNavigationCommand,
              req.id == windowState.editorNavigationChannel.lastWorkspaceSearchNavigationID
        else { return }
        cancelPendingEditorNavigationIfNeeded(file: file, line: line)
    }

    /// Supersede any find (or other) navigation already on the shared channel with a newer cancel.
    func cancelPublishedFindNavigationOnSharedChannel(file: StaticString = #fileID, line: UInt = #line) {
        let id = advanceEditorNavigationGeneration()
        editorFindHost.lastPublishedFindNavigationID = id
        publishEditorNavigationCommand(.cancel(id: id), file: file, line: line)
    }

    /// The same for work that runs on every key. Behind a closed bar it publishes only while the channel
    /// holds a navigation: after a cancel the editor has none left to apply, and another cancel would only
    /// update the whole window. The ID always advances, so no find navigation issued before now can reach
    /// the channel.
    ///
    /// With the bar open it always publishes. Skipping only the cancel would slow typing down: Find's wait
    /// before it counts again would start earlier, and the counter would come back just before the next key
    /// (`docs/editor-find-gates.md` F4).
    func cancelPendingFindNavigationIfNeeded(file: StaticString = #fileID, line: UInt = #line) {
        if !editorFindHost.ui.isBarVisible {
            guard case .navigate? = windowState.editorNavigationCommand else {
                editorFindHost.lastPublishedFindNavigationID = advanceEditorNavigationGeneration()
                return
            }
        }
        cancelPublishedFindNavigationOnSharedChannel(file: file, line: line)
    }

    /// Keep the last channel writes available to hosted timeout diagnostics. Origin is the
    /// caller of the cancellation helper, so reload and lifecycle cancels are distinguishable.
    func publishEditorNavigationCommand(
        _ command: EditorNavigationCommand?,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if DEBUG
            let prev = String(describing: windowState.editorNavigationCommand)
            windowState.editorNavigationChannel.writeHistory.append(
                "\(file):\(line) previous=\(prev) next=\(String(describing: command))"
            )
            if windowState.editorNavigationChannel.writeHistory.count > 24 {
                windowState.editorNavigationChannel.writeHistory
                    .removeFirst(windowState.editorNavigationChannel.writeHistory.count - 24)
            }
        #endif
        windowState.editorNavigationCommand = command
    }

    func cancelPendingEditorNavigationIfNeeded(force: Bool = false, file: StaticString = #fileID, line: UInt = #line) {
        if !force { guard case .navigate? = windowState.editorNavigationCommand else { return } }
        publishEditorNavigationCommand(.cancel(id: advanceEditorNavigationGeneration()), file: file, line: line)
    }

    func cancelPendingEditorNavigationIfNeeded(
        targeting session: DocumentSession,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        guard case let .navigate(req)? = windowState.editorNavigationCommand,
              let id = editorDocumentIdentity(for: session), req.documentIdentity == id
        else { return }
        publishEditorNavigationCommand(.cancel(id: advanceEditorNavigationGeneration()), file: file, line: line)
    }

    func issueWorkspaceSearchEditorNavigation(
        documentIdentity: EditorDocumentIdentity, selection: NSRange, shouldFocusEditor: Bool = true
    ) {
        let id = advanceEditorNavigationGeneration()
        windowState.editorNavigationChannel.lastWorkspaceSearchNavigationID = id
        publishEditorNavigationCommand(.navigate(EditorNavigationRequest(
            id: id, documentIdentity: documentIdentity, selection: selection, shouldFocusEditor: shouldFocusEditor
        )))
    }

    @discardableResult
    func advanceEditorNavigationGeneration() -> UInt64 {
        precondition(editorNavigationGeneration < .max, "Editor navigation generation exhausted")
        editorNavigationGeneration += 1
        return editorNavigationGeneration
    }
}
