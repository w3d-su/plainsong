import AppKit
import STTextView

/// How a source edit groups with the editor's undo steps (`docs/preview-text-editing-design.md`
/// §2.8, §2.10).
public enum EditorSourceEditUndoGrouping: Equatable, Sendable {
    /// Typing: an insertion continues the run of insertions it ends, or starts one. Any
    /// other edit is a step of its own.
    case typing
    /// A step of its own, which nothing joins, even when it inserts at the end of a run:
    /// Return, Shift-Return, and a Backspace that joins or removes blocks.
    case ownStep
    /// The first edit of a new step: it never continues a run, and as an insertion it
    /// starts one that the typing after it joins. The first text of a block that was in
    /// the preview only.
    case startsStep
}

/// One edit of the source planned outside the editor: an edit made in the preview
/// (`docs/preview-text-editing-design.md` §2.7). The range is in UTF-16 units of the source
/// at `sourceRevision`, and `expected` is the text that range holds.
public struct EditorSourceEditRequest: Equatable, Sendable {
    public let documentIdentity: EditorDocumentIdentity?
    public let sourceRevision: Int
    public let range: NSRange
    public let expected: String
    public let replacement: String
    public let undoGrouping: EditorSourceEditUndoGrouping

    public init(
        documentIdentity: EditorDocumentIdentity?,
        sourceRevision: Int,
        range: NSRange,
        expected: String,
        replacement: String,
        undoGrouping: EditorSourceEditUndoGrouping = .typing
    ) {
        self.documentIdentity = documentIdentity
        self.sourceRevision = sourceRevision
        self.range = range
        self.expected = expected
        self.replacement = replacement
        self.undoGrouping = undoGrouping
    }
}

/// Why a source edit did not change the source.
public enum EditorSourceEditRefusal: Equatable, Sendable, Error {
    case staleIdentity
    case staleRevision
    case markedText
    /// The range is outside the source or does not hold the expected text.
    case rangeMismatch
    case unauthorized
    /// Experimental WYSIWYG folds part of the range (`EditorReplaceRefusal`). Its proof
    /// covers non-empty ranges only, so under WYSIWYG presentation every insertion is
    /// refused. The preview, which sends these edits, is never shown beside it.
    case rangeNotRevealed
    case writerPreflightFailed
    /// The native insertion was refused, or its publication was rejected and restored.
    case writeNotApplied
}

public enum EditorSourceEditOutcome: Equatable, Sendable {
    /// The observed source is exactly the planned one, at this newer revision.
    case applied(revision: Int)
    /// The insert ran, but the observed source is not the planned one.
    case unverifiedWrite
    case refused(EditorSourceEditRefusal)
}

/// A source edit App routes to the editor mounted in one window.
@MainActor
public struct EditorSourceEditCommand {
    public let request: EditorSourceEditRequest
    /// App's side-effect-free decision for the session, checked before and after writer activation.
    public let authorization: EditorReplaceAuthorization
    /// Live editor installations App has registered for that session.
    public let installations: Set<EditorDocumentBindingInstallation>

    public init(
        request: EditorSourceEditRequest,
        authorization: EditorReplaceAuthorization,
        installations: Set<EditorDocumentBindingInstallation>
    ) {
        self.request = request
        self.authorization = authorization
        self.installations = installations
    }
}

public enum EditorSourceEditDelivery: Equatable, Sendable {
    case delivered(EditorSourceEditOutcome)
    /// The window has no editor.
    case noEditorInWindow
    /// The window's editor is not a live, installed binding of the command's session.
    case editorNotInstalled
}

/// Routes a source edit to the editor mounted in a window, whatever has focus there: the
/// edit is typed in the preview, so the editor is not first responder.
@MainActor
public enum EditorSourceEditDispatcher {
    public static func send(_ command: EditorSourceEditCommand,
                            toEditorIn window: NSWindow) -> EditorSourceEditDelivery
    {
        guard let textView = EditorReplaceCommandDispatcher.installedEditor(in: window) else {
            return .noEditorInWindow
        }
        guard let coordinator = installedCoordinator(of: textView, showingOneOf: command.installations) else {
            return .editorNotInstalled
        }
        return .delivered(coordinator.performSourceEdit(
            command.request,
            authorization: command.authorization,
            in: textView
        ))
    }

    /// The undo manager of the editor mounted in `window`: the stack source edits are
    /// steps of. Undo asked for while the preview has the focus goes to it. Nil where
    /// `send` would not deliver, while the editor shows none of `installations` or is
    /// between documents, while read-only, and while it composes marked text.
    public static func undoManager(
        ofEditorIn window: NSWindow,
        installations: Set<EditorDocumentBindingInstallation>
    ) -> UndoManager? {
        guard let textView = EditorReplaceCommandDispatcher.installedEditor(in: window),
              installedCoordinator(of: textView, showingOneOf: installations) != nil,
              textView.isEditable, !textView.hasMarkedText()
        else {
            return nil
        }
        return textView.undoManager
    }

    private static func installedCoordinator(
        of textView: STTextView,
        showingOneOf installations: Set<EditorDocumentBindingInstallation>
    ) -> MarkdownTextViewCoordinator? {
        guard let coordinator = textView.textDelegate as? MarkdownTextViewCoordinator,
              coordinator.isPreparedDocumentInstalled,
              let installation = coordinator.currentDocumentBindingInstallation,
              installations.contains(installation)
        else {
            return nil
        }
        return coordinator
    }
}
