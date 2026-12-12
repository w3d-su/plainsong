import AppKit
import SwiftUI

/// Owned AppKit single-line replacement field (`docs/editor-replace-gates.md` §5.1, §5.5).
///
/// An `NSTextField` rather than a SwiftUI `TextField`, for the same reason as the query field:
/// App must be able to read this field editor's live marked text at command boundaries (it is
/// the third marked-text owner), and Return / Escape must reach `doCommandBy` so the input
/// context keeps them during composition. It has **no focus token**: Tab or a click reaches
/// it, so it never competes with the query field's receipt.
///
/// The value is literal and single-line. Pasted line breaks are kept and rejected by App's
/// validation with an explicit field error instead of being converted silently.
struct EditorReplaceField: NSViewRepresentable {
    @Binding var text: String
    /// The field error, tied to the field for VoiceOver as its help text.
    var errorText: String?
    /// Return without marked text, with the window hosting this field.
    var onSubmit: (NSWindow?) -> Void
    /// Escape without marked text.
    var onEscape: () -> Void
    var onOwnerMount: (NSTextField) -> Void
    var onOwnerUnmount: (NSTextField) -> Void
    /// Focus hand-off when the field leaves its window while it (or its field editor) has focus.
    var onRemovalWhileFocused: (NSWindow) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit, onEscape: onEscape)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = EditorFindOwnedTextField(string: text)
        field.isBordered = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.drawsBackground = true
        field.focusRingType = .default
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byClipping
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.placeholderString = EditorFindAccessibility.replacementFieldPlaceholder
        field.setAccessibilityLabel(EditorFindAccessibility.replacementFieldLabel)
        field.setAccessibilityIdentifier(EditorFindAccessibility.replacementField)
        field.delegate = context.coordinator
        field.isEditable = true
        field.isSelectable = true
        context.coordinator.onOwnerUnmount = onOwnerUnmount
        field.onRemovalWhileFocused = onRemovalWhileFocused
        field.setAccessibilityHelp(errorText)
        onOwnerMount(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.onSubmit = onSubmit
        coordinator.onEscape = onEscape
        (field as? EditorFindOwnedTextField)?.onRemovalWhileFocused = onRemovalWhileFocused
        if field.accessibilityHelp() != errorText {
            field.setAccessibilityHelp(errorText)
        }
        coordinator.applyExternalText(text, to: field)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.onOwnerUnmount(field)
    }

    @MainActor
    final class Coordinator: SourceTextFieldCoordinator {
        var onSubmit: (NSWindow?) -> Void
        var onEscape: () -> Void
        var onOwnerUnmount: (NSTextField) -> Void = { _ in }

        init(text: Binding<String>, onSubmit: @escaping (NSWindow?) -> Void, onEscape: @escaping () -> Void) {
            self.onSubmit = onSubmit
            self.onEscape = onEscape
            super.init(text: text)
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            (obj.object as? EditorFindOwnedTextField)?.fieldEditorIsActive = true
        }

        override func controlTextDidEndEditing(_ obj: Notification) {
            (obj.object as? EditorFindOwnedTextField)?.fieldEditorIsActive = false
            super.controlTextDidEndEditing(obj)
        }

        /// Return and Escape belong to the input context while marked text exists; afterwards
        /// a fresh Return is a fresh explicit Replace. Nothing is queued across composition.
        func control(
            _: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            let isNewline = commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
            let isEscape = commandSelector == #selector(NSResponder.cancelOperation(_:))
            guard !textView.hasMarkedText() else { return false }
            if isNewline {
                onSubmit(textView.window)
                return true
            }
            if isEscape {
                onEscape()
                return true
            }
            return false
        }
    }
}
