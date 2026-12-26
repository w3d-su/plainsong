import EditorKit
import Foundation

/// App-owned ordering, ownership and DEBUG diagnostics for the shared navigation channel.
@MainActor
final class EditorNavigationChannelState {
    var generation: UInt64 = 0
    var lastWorkspaceSearchNavigationID: UInt64?
    #if DEBUG
        var writeHistory: [String] = []
    #endif
}

@MainActor
extension AppState {
    var editorNavigationGeneration: UInt64 {
        get { editorNavigationChannel.generation }
        set { editorNavigationChannel.generation = newValue }
    }

    /// Search query/reload invalidation is scoped to the last workspace-search publication.
    /// Document/text lifecycle and explicit search activation still use the general cancel.
    func cancelPendingWorkspaceSearchNavigationIfNeeded(
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        guard case let .navigate(request)? = editorNavigationCommand,
              request.id == editorNavigationChannel.lastWorkspaceSearchNavigationID
        else { return }
        cancelPendingEditorNavigationIfNeeded(file: file, line: line)
    }

    /// Supersede any find (or other) navigation already on the shared channel with a newer cancel.
    func cancelPublishedFindNavigationOnSharedChannel(
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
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
    func cancelPendingFindNavigationIfNeeded(
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        if !editorFindHost.ui.isBarVisible {
            guard case .navigate? = editorNavigationCommand else {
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
            editorNavigationChannel.writeHistory.append(
                "\(file):\(line) previous=\(String(describing: editorNavigationCommand)) next=\(String(describing: command))"
            )
            if editorNavigationChannel.writeHistory.count > 24 {
                editorNavigationChannel.writeHistory.removeFirst(editorNavigationChannel.writeHistory.count - 24)
            }
        #endif
        editorNavigationCommand = command
    }
}
