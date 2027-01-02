import AppKit
import STTextView

/// App-facing selection & focus probe keeping concrete STTextView types inside EditorKit.
@MainActor
public enum EditorSelectionProbe {
    /// Test seam: stands in for `NSApp.keyWindow` in every `keyWindow…` entry point.
    ///
    /// A test process cannot make a programmatic window key (`NSApp.keyWindow` stays nil when
    /// the host app is not active), so without this there is no way to tell a window-scoped
    /// implementation from one that consults the global key window — both answer identically.
    /// Production leaves this `nil`. Deliberately **internal**: reachable through
    /// `@testable import EditorKit`, so no production client can mutate global probe state.
    static var keyWindowOverrideForTesting: (() -> NSWindow?)?

    /// Selected UTF-16 range of the key window's Plainsong editor **regardless of which view
    /// is first responder**, together with the provenance of the source it belongs to.
    ///
    /// It answers "what has the editor actually applied, and to which document revision" —
    /// what ⌘E needs while the find field owns focus. A range alone is not safe to consume:
    /// during a document switch or a same-URL Reload the native view can still hold the
    /// previous source, so a caller must check the identity and revision it came from before
    /// interpreting the offsets against its own current text.
    public static func keyWindowAppliedEditorSelection() -> EditorAppliedSelection? {
        (keyWindowOverrideForTesting?() ?? NSApp.keyWindow).flatMap(appliedEditorSelection(in:))
    }

    /// Whether the key window's first responder is the Plainsong editor text view.
    public static func keyWindowHasEditorFocus() -> Bool {
        (keyWindowOverrideForTesting?() ?? NSApp.keyWindow).map(hasEditorFocus(in:)) ?? false
    }

    /// Whether **this** window's first responder is the Plainsong editor text view.
    ///
    /// Window-scoped on purpose: `keyWindowHasEditorFocus()` answers about `NSApp.keyWindow`,
    /// which is the wrong question — and a wrong answer — for a caller asking about a
    /// specific window while a different one holds editor focus.
    public static func hasEditorFocus(in window: NSWindow) -> Bool {
        editorTextView(focusedIn: window) != nil
    }

    /// Window-scoped seam; see `appliedEditorSelection(in:)`.
    static func editorSelection(in window: NSWindow) -> NSRange? {
        focusedSTTextView(in: window)?.selectedRange()
    }

    /// Window-scoped seam. Test runners do not reliably report a programmatic window as
    /// `NSApp.keyWindow`, so the rule is exercised here instead of behind a skip.
    static func appliedEditorSelection(in window: NSWindow) -> EditorAppliedSelection? {
        guard let editor = window.contentView?.firstPlainsongEditorView as? STTextView else { return nil }
        let coord = editor.textDelegate as? MarkdownTextViewCoordinator
        return EditorAppliedSelection(
            documentIdentity: coord?.currentDocumentIdentity,
            sourceRevision: coord?.currentInstalledSourceSnapshot?.revision,
            isDocumentInstalled: coord?.isPreparedDocumentInstalled ?? false, range: editor.selectedRange()
        )
    }

    /// UTF-16 range currently inside the editor viewport, regardless of first responder.
    /// Hosted navigation gates use this to prove `scrollRangeToVisible` revealed a match.
    static func visibleTextRange(in window: NSWindow) -> NSRange? {
        (window.contentView?.firstPlainsongEditorView as? STTextView).flatMap(MarkdownTextView.visibleTextRange(of:))
    }

    /// The installed editor must still be the exact writer of the current revision.
    /// A live binding alone cannot publish an Undo or Redo.
    public static func previewUndoTarget(
        in window: NSWindow, writer: EditorDocumentBindingInstallation
    ) -> NSResponder? {
        guard let editor = EditorReplaceCommandDispatcher.installedEditor(in: window),
              editor.isEditable, !editor.hasMarkedText(),
              let coord = editor.textDelegate as? MarkdownTextViewCoordinator,
              coord.isPreparedDocumentInstalled, coord.canProveCurrentInstalledSource(),
              coord.currentDocumentBindingInstallation == writer, let edit = coord.lastNativeEdit,
              edit.binding == writer.bindingID, edit.revision == coord.currentInstalledSourceSnapshot?.revision
        else { return nil }
        return editor
    }

    /// The editor in `window` when it, or its field editor, is the first responder.
    public static func editorTextView(focusedIn window: NSWindow) -> NSView? {
        if let tv = focusedSTTextView(in: window) { return tv }
        let id = EditorAccessibility.textViewIdentifier
        guard let first = window.firstResponder else { return nil }
        if let tv = first as? NSTextView, let sup = tv.superview,
           let hit = sequence(first: sup, next: \.superview).first(where: { $0.accessibilityIdentifier() == id })
        { return hit }
        return (first as? NSView).flatMap { $0.accessibilityIdentifier() == id ? $0 : nil }
    }

    private static func focusedSTTextView(in window: NSWindow) -> STTextView? {
        guard let first = window.firstResponder else { return nil }
        let id = EditorAccessibility.textViewIdentifier
        if let tv = first as? STTextView, tv.accessibilityIdentifier() == id { return tv }
        if let tv = first as? NSTextView, let doc = tv.enclosingScrollView?.documentView as? STTextView,
           doc.accessibilityIdentifier() == id { return doc }
        return nil
    }
}
