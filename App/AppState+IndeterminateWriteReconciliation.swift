import Foundation
import MarkdownCore
import WorkspaceKit

/// Prompts for a document whose last write may or may not have reached the disk.
@MainActor
extension AppState {
    func refreshIndeterminateFileWriteReconciliation(for session: DocumentSession) {
        let record = registry.table[session: ObjectIdentifier(session)]
        guard record.indeterminateWrite != nil, let context = record.indeterminateWriteContext else {
            for window in registry.connectedWindows where window.shownSession === session {
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
            return
        }
        switch WorkspaceNoFollowFileInspector.status(at: context.location) {
        case .regular:
            reconcileRegularIndeterminateWrite(for: session, context: context)
        case .missing:
            let destination = context.location.fileURL
            registry.setDetached(true, for: destination)
            clearExternalChangeConflict(at: destination)
            registry.table[url: destination].lastKnownDiskHash = nil
            registry.table[url: destination].lastKnownDiskModificationDate = nil
            registry.sessionPolicy.updateDirtyState(for: destination, isDirty: true)
            cancelAutosave(for: session)
            for window in registry.connectedWindows where window.shownSession === session {
                window.indeterminateFileWriteReconciliationPrompt = nil
                window.externalChangePrompt = nil
                window.missingFilePrompt = MissingFilePrompt(fileURL: destination)
            }
        case .symbolicLink:
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .symbolicLink)
        case .notRegularFile:
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .notRegularFile)
        case .unreadable:
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .unreadable)
        }
    }

    private func reconcileRegularIndeterminateWrite(
        for session: DocumentSession, context: IndeterminateSessionWriteContext
    ) {
        do {
            let preparedRead = try prepareEditorImageAssetDocumentRead(
                fileStore: registry.fileStore, at: context.location
            )
            let observed = preparedRead.result
            let destination = context.location.fileURL
            cancelAutosave(for: session)
            registry.setDetached(false, for: destination)
            registry.setPendingExternalText(observed.file.text, for: destination)
            registry.setPendingExternalFileVersion(
                ObservedRetainedFileVersion(
                    location: context.location, result: observed,
                    preparedImageAssetAuthority: preparedRead.preparedAuthority
                ),
                for: destination
            )
            registry.table[url: destination].lastKnownDiskHash = Self.contentHash(observed.file.text)
            registry.table[url: destination].lastKnownDiskModificationDate = nil
            for window in registry.connectedWindows where window.shownSession === session {
                window.indeterminateFileWriteReconciliationPrompt = nil
                window.missingFilePrompt = nil
                window.externalChangePrompt = ExternalChangePrompt(fileURL: destination)
            }
        } catch {
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .unreadable)
        }
    }

    private func exposeUnavailableIndeterminateFileWrite(
        for session: DocumentSession, context: IndeterminateSessionWriteContext,
        state: IndeterminateFileWriteReconciliationState
    ) {
        cancelAutosave(for: session)
        for window in registry.connectedWindows where window.shownSession === session {
            window.externalChangePrompt = nil
            window.missingFilePrompt = nil
            window.indeterminateFileWriteReconciliationPrompt = IndeterminateFileWriteReconciliationPrompt(
                fileURL: context.location.fileURL, state: state
            )
        }
    }
}
