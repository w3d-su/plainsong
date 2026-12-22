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
    /// The document's version before the admitted edit the App is applying right now.
    var applyingFromVersion: Int?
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
        guard allowsTextEditing, let session else { return }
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
            textEdits.applyingFromVersion = versionBefore
            let applied = onTextEdited(edit, session) && session.version > versionBefore
            // A render submitted during the write has already recorded the edit.
            let recorded = textEdits.applyingFromVersion == nil
            textEdits.applyingFromVersion = nil
            if applied {
                if !recorded {
                    textEdits.chain.recordApplied(version: session.version)
                }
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
    func textEditReference(forRender renderID: Int, version: Int, session: DocumentSession?) -> TextEditReference? {
        if session !== textEdits.document {
            textEdits = PreviewTextEditState(document: session, firstRenderID: renderID)
        }
        // The App may render from inside the write, before `handleTextEdited` sees it return.
        // That render shows the edit being applied, and must carry its name.
        if let before = textEdits.applyingFromVersion, version > before {
            textEdits.chain.recordApplied(version: version)
            textEdits.applyingFromVersion = nil
        }
        return session == nil ? nil : textEdits.chain.reference(forVersion: version)
    }
}
