import Foundation
import MarkdownCore

/// A source edit the preview planned: a UTF-16 range of the document's source, the text
/// that range holds, what replaces it, and how it groups with the editor's undo steps.
public struct PreviewTextEdit: Equatable, Sendable {
    public let range: NSRange
    public let expected: String
    public let replacement: String
    /// Nil for typing.
    public let undoStep: TextEditUndoStep?

    public init(range: NSRange, expected: String, replacement: String, undoStep: TextEditUndoStep? = nil) {
        self.range = range
        self.expected = expected
        self.replacement = replacement
        self.undoStep = undoStep
    }
}

/// What the controller keeps about the text edits made in its preview.
struct PreviewTextEditState {
    var chain = PreviewTextEditChain()
    weak var document: DocumentSession?
    /// The first render submitted for `document` since it was shown.
    var firstRenderID = 0
    /// Synchronous renders can see a writer rekey before the actual text change.
    var applying: ApplyingEdit?

    struct ApplyingEdit {
        let version: Int
        let source: String
        let reference: TextEditReference
    }
}

#if os(macOS)
    import AppKit

    public extension PreviewController {
        /// The window the preview is shown in. A text edit goes to the editor mounted there.
        var hostWindow: NSWindow? {
            webView.window
        }
    }

    extension PreviewController: PreviewUndoRouting {
        var textEditUndoManager: UndoManager? {
            allowsTextEditing ? textEditUndoManagerProvider?() : nil
        }
    }
#endif

extension PreviewController {
    /// Applies an edit the preview planned, or refuses it. The refusal that ends a chain
    /// renders the document again so the preview shows the source it has. iOS presents no
    /// `DocumentSession` here, and no edit is applied there.
    func handleTextEdited(_ payload: TextEditedPayload, session: DocumentSession?, nextRenderID: Int) {
        guard allowsTextEditing, let session, textEdits.applying == nil else { return }
        let versionBefore = session.version
        let refusal = textEdits.chain.admit(
            payload,
            documentVersion: versionBefore,
            renderIDs: textEdits.firstRenderID ..< nextRenderID
        )
        // Nothing to render again: the edit names no render of the shown document, whose own
        // render is already submitted, or its chain's refusal already rendered it again.
        if refusal == .unknownRender || refusal == .chainRefused {
            return
        }
        if refusal == nil, let onTextEdited {
            let edit = PreviewTextEdit(
                range: NSRange(location: payload.offset, length: payload.length),
                expected: payload.expected,
                replacement: payload.replacement,
                undoStep: payload.undoStep
            )
            let reference = TextEditReference(renderID: payload.renderID, sequence: payload.sequence)
            textEdits.applying = PreviewTextEditState.ApplyingEdit(
                version: versionBefore, source: session.text, reference: reference
            )
            let applied = onTextEdited(edit, session)
            // Switching away (even away and back), disabling editing or reloading the page
            // replaces the entire state. The old callback owns neither its chain nor a retry.
            guard textEdits.document === session, textEdits.applying != nil else { return }
            textEdits.applying = nil
            if applied, session.version > versionBefore {
                textEdits.chain.recordApplied(version: session.version)
                return
            }
        }
        textEdits.chain.recordRefused(payload)
        resubmitTextEditSource(session)
    }

    func resubmitTextEditSource(_ session: DocumentSession) {
        // The render carries no edit's name, which tells the preview its edits stopped.
        _ = submitRender(
            DocumentTextChange(
                text: session.text,
                version: session.version,
                fileKind: session.fileKind,
                fileURL: session.fileURL
            ),
            session: session
        )
    }

    /// The chain's name for a render of `version`, and the start of a new chain when the
    /// render shows another document.
    func textEditReference(
        forRender renderID: Int,
        change: DocumentTextChange,
        session: DocumentSession?
    ) -> TextEditReference? {
        if session !== textEdits.document {
            textEdits = PreviewTextEditState(document: session, firstRenderID: renderID)
        }
        guard session != nil else { return nil }
        // Name a render inside the callback without advancing the chain. Unchanged source
        // still shows the preceding edit, so the page can skip it as superseded.
        if let applying = textEdits.applying, change.version > applying.version {
            let edit = applying.reference
            if ExactSourceText.matches(change.text, applying.source) {
                return TextEditReference(renderID: edit.renderID, sequence: edit.sequence - 1)
            }
            return edit
        }
        return textEdits.chain.reference(forVersion: change.version)
    }
}
