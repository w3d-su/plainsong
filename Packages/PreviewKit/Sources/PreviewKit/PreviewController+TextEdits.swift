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
        let edit: PreviewTextEdit
        private let range: Range<String.Index>
        var sawReentrantEdit = false

        init?(payload: TextEditedPayload, version: Int, source: String) {
            let requested = NSRange(location: payload.offset, length: payload.length)
            let units = source.utf16
            guard requested.fits(inUTF16Length: units.count) else { return nil }
            let start = String.Index(utf16Offset: requested.location, in: source)
            let end = String.Index(utf16Offset: NSMaxRange(requested), in: source)
            guard start.samePosition(in: source.unicodeScalars) != nil,
                  end.samePosition(in: source.unicodeScalars) != nil,
                  units[start ..< end].elementsEqual(payload.expected.utf16)
            else { return nil }
            self.version = version
            self.source = source
            reference = TextEditReference(renderID: payload.renderID, sequence: payload.sequence)
            edit = PreviewTextEdit(
                range: requested, expected: payload.expected, replacement: payload.replacement,
                undoStep: payload.undoStep
            )
            range = start ..< end
        }

        /// Compare the three pieces directly for native strings. A second full document
        /// allocation per keystroke would duplicate the editor's planned source.
        func matchesResult(_ result: String) -> Bool {
            let matches = source.utf8.withContiguousStorageIfAvailable { before in
                result.utf8.withContiguousStorageIfAvailable { after in
                    let prefix = source.utf8.distance(from: source.startIndex, to: range.lowerBound)
                    let suffix = source.utf8.distance(from: range.upperBound, to: source.endIndex)
                    guard after.count == prefix + edit.replacement.utf8.count + suffix else { return false }
                    return after.prefix(prefix).elementsEqual(before.prefix(prefix))
                        && after.suffix(suffix).elementsEqual(before.suffix(suffix))
                        && after[prefix ..< (after.count - suffix)].elementsEqual(edit.replacement.utf8)
                }
            }
            if let matches = matches ?? nil { return matches }
            let planned = (source as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
            return ExactSourceText.matches(result, planned)
        }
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
        guard allowsTextEditing, let session, textEdits.document === session else { return }
        let renderIDs = textEdits.firstRenderID ..< nextRenderID
        if textEdits.applying != nil {
            // A nested run loop can deliver more optimistic edits before this write
            // settles. Resync once, after the outer callback has finished publishing.
            if renderIDs.contains(payload.renderID) { textEdits.applying?.sawReentrantEdit = true }
            return
        }
        let versionBefore = session.version
        let refusal = textEdits.chain.admit(
            payload,
            documentVersion: versionBefore,
            renderIDs: renderIDs
        )
        // Nothing to render again: the edit names no render of the shown document, whose own
        // render is already submitted, or its chain's refusal already rendered it again.
        if refusal == .unknownRender || refusal == .chainRefused {
            return
        }
        if refusal == nil, let onTextEdited,
           let plan = PreviewTextEditState.ApplyingEdit(payload: payload, version: versionBefore, source: session.text)
        {
            textEdits.applying = plan
            let applied = onTextEdited(plan.edit, session)
            // Switching away (even away and back), disabling editing or reloading the page
            // replaces the entire state. The old callback owns neither its chain nor a retry.
            guard textEdits.document === session, let applying = textEdits.applying else { return }
            textEdits.applying = nil
            if applied, !applying.sawReentrantEdit, session.version > versionBefore,
               applying.matchesResult(session.text)
            {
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
            return applying.matchesResult(change.text) ? edit : nil
        }
        return textEdits.chain.reference(forVersion: change.version)
    }
}
