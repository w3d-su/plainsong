import AppKit
import EditorKit
import MarkdownCore
import PreviewKit

@MainActor
extension AppState {
    /// Applies a source edit the preview planned (`docs/preview-text-editing-design.md`
    /// §2.7) through the editor mounted in `window`, so it takes the path typing takes:
    /// the writer, the publication, and the editor's undo stack. The commit decision is the
    /// one a Replace gets. Returns whether the source is now the planned one.
    func applyPreviewTextEdit(_ edit: PreviewTextEdit, in session: DocumentSession, window: NSWindow?) -> Bool {
        guard session === shownSession, let window else { return false }
        let command = EditorSourceEditCommand(
            request: EditorSourceEditRequest(
                documentIdentity: editorDocumentIdentity(for: session),
                sourceRevision: session.version,
                range: edit.range,
                expected: edit.expected,
                replacement: edit.replacement,
                undoGrouping: edit.editorUndoGrouping
            ),
            authorization: EditorReplaceAuthorization { [weak self, weak session] in
                MainActor.assumeIsolated {
                    guard let self, let session else { return false }
                    return self.editorReplaceAuthorizationDecision(for: session) == .allowed
                }
            },
            installations: liveEditorDocumentBindingInstallations(for: session)
        )
        guard case .delivered(.applied) = EditorSourceEditDispatcher.send(command, toEditorIn: window) else {
            return false
        }
        return true
    }
}

extension PreviewTextEdit {
    /// The editor's grouping for the step the preview asked for.
    var editorUndoGrouping: EditorSourceEditUndoGrouping {
        switch undoStep {
        case nil: .typing
        case .own: .ownStep
        case .first: .startsStep
        }
    }
}
