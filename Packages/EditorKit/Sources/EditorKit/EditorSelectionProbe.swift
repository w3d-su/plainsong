import AppKit
import STTextView

/// Applied UTF-16 selection together with the document revision it belongs to.
public struct EditorAppliedSelection: Equatable, Sendable {
    public let documentIdentity: EditorDocumentIdentity?
    public let sourceRevision: Int?
    public let isDocumentInstalled: Bool
    public let range: NSRange

    public init(
        documentIdentity: EditorDocumentIdentity?, sourceRevision: Int?,
        isDocumentInstalled: Bool, range: NSRange
    ) {
        self.documentIdentity = documentIdentity
        self.sourceRevision = sourceRevision
        self.isDocumentInstalled = isDocumentInstalled
        self.range = range
    }
}

/// App-facing selection & focus probe keeping concrete STTextView types inside EditorKit.
@MainActor
public enum EditorSelectionProbe {
    static var keyWindowOverrideForTesting: (() -> NSWindow?)?

    private static var currentKeyWindow: NSWindow? {
        keyWindowOverrideForTesting?() ?? NSApp.keyWindow
    }

    public static func keyWindowEditorSelection() -> NSRange? {
        currentKeyWindow.flatMap(editorSelection(in:))
    }

    static func editorSelection(in window: NSWindow) -> NSRange? {
        guard let first = window.firstResponder else { return nil }
        if let tv = first as? STTextView, tv.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier {
            return tv.selectedRange()
        }
        if let tv = first as? NSTextView,
           let doc = tv.enclosingScrollView?.documentView as? STTextView,
           doc.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
        {
            return doc.selectedRange()
        }
        return nil
    }

    public static func keyWindowAppliedEditorSelection() -> EditorAppliedSelection? {
        currentKeyWindow.flatMap(appliedEditorSelection(in:))
    }

    static func appliedEditorSelection(in window: NSWindow) -> EditorAppliedSelection? {
        guard let root = window.contentView,
              let editor = findEditorView(in: root) as? STTextView
        else { return nil }
        let coordinator = editor.textDelegate as? MarkdownTextViewCoordinator
        return EditorAppliedSelection(
            documentIdentity: coordinator?.currentDocumentIdentity,
            sourceRevision: coordinator?.currentInstalledSourceSnapshot?.revision,
            isDocumentInstalled: coordinator?.isPreparedDocumentInstalled ?? false,
            range: editor.selectedRange()
        )
    }

    static func visibleTextRange(in window: NSWindow) -> NSRange? {
        guard let root = window.contentView,
              let editor = findEditorView(in: root) as? STTextView
        else { return nil }
        return MarkdownTextView.visibleTextRange(of: editor)
    }

    public static func keyWindowHasEditorFocus() -> Bool {
        currentKeyWindow.map(hasEditorFocus(in:)) ?? false
    }

    public static func hasEditorFocus(in window: NSWindow) -> Bool {
        editorSelection(in: window) != nil || editorTextView(focusedIn: window) != nil
    }

    public static func keyWindowEditorTextView() -> NSView? {
        currentKeyWindow.flatMap(editorTextView(focusedIn:))
    }

    public static func editorTextView(focusedIn window: NSWindow) -> NSView? {
        guard let first = window.firstResponder else { return nil }
        if let tv = first as? STTextView, tv.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier {
            return tv
        }
        if let tv = first as? NSTextView {
            if let doc = tv.enclosingScrollView?.documentView as? STTextView,
               doc.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
            {
                return doc
            }
            var view: NSView? = tv.superview
            while let current = view {
                if current.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier { return current }
                view = current.superview
            }
        }
        if let view = first as? NSView, view.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier {
            return view
        }
        return nil
    }

    private static func findEditorView(in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier { return view }
        for subview in view.subviews {
            if let match = findEditorView(in: subview) { return match }
        }
        return nil
    }
}
