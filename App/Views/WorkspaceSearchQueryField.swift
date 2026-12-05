import AppKit
import SwiftUI

/// AppKit-backed Search query field.
///
/// Owns the concrete `NSTextField` so focus identity never depends on sibling hierarchy scans.
/// The field is stamped with `WorkspaceSearchFieldFocus.accessibilityIdentifier` at creation and
/// registered on the window's `WindowKeyStateTracker`.
///
/// Keyboard (WS3C PR C):
/// - ↓ → move selection/focus into the results list (`onMoveDownToResults`)
/// - Escape → return focus to the editor without clearing query/results (`onEscapeToEditor`)
///
/// While the field editor has IME marked text (Zhuyin/Pinyin), ↓ and Escape belong to the
/// input context, the composing value is not published as a query, and the field is not
/// overwritten from the binding.
struct WorkspaceSearchQueryField: NSViewRepresentable {
    @Binding var text: String
    @ObservedObject var windowKeyState: WindowKeyStateTracker
    var isEnabled: Bool
    var onMoveDownToResults: (() -> Void)?
    var onEscapeToEditor: (() -> Void)?
    var onFocusTraversal: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            onMoveDownToResults: onMoveDownToResults,
            onEscapeToEditor: onEscapeToEditor,
            onFocusTraversal: onFocusTraversal
        )
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .default
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = WorkspaceSearchFieldFocus.placeholder
        field.setAccessibilityLabel(WorkspaceSearchFieldFocus.accessibilityLabel)
        WorkspaceSearchFieldFocus.stampSearchFieldIdentity(on: field)
        field.delegate = context.coordinator
        field.isEditable = isEnabled
        field.isSelectable = true
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onMoveDownToResults = onMoveDownToResults
        context.coordinator.onEscapeToEditor = onEscapeToEditor
        context.coordinator.onFocusTraversal = onFocusTraversal

        context.coordinator.applyExternalText(text, to: field)
        field.isEditable = isEnabled
        field.placeholderString = WorkspaceSearchFieldFocus.placeholder
        WorkspaceSearchFieldFocus.stampSearchFieldIdentity(on: field)

        if let window = field.window {
            windowKeyState.attach(to: window)
        }
        windowKeyState.bindSearchField(field)
    }

    @MainActor
    final class Coordinator: SourceTextFieldCoordinator {
        var onMoveDownToResults: (() -> Void)?
        var onEscapeToEditor: (() -> Void)?
        var onFocusTraversal: (() -> Void)?

        init(
            text: Binding<String>,
            onMoveDownToResults: (() -> Void)?,
            onEscapeToEditor: (() -> Void)?,
            onFocusTraversal: (() -> Void)?
        ) {
            self.onMoveDownToResults = onMoveDownToResults
            self.onEscapeToEditor = onEscapeToEditor
            self.onFocusTraversal = onFocusTraversal
            super.init(text: text)
        }

        func control(
            _: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            // ↓ picks a candidate and Escape cancels the composition; Tab stays with the
            // input context too.
            if textView.hasMarkedText() {
                return false
            }
            // Only swallow when a callback is installed; otherwise let AppKit handle the key.
            if commandSelector == #selector(NSResponder.moveDown(_:)),
               let onMoveDownToResults
            {
                onMoveDownToResults()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)),
               let onEscapeToEditor
            {
                onEscapeToEditor()
                return true
            }
            if commandSelector == #selector(NSResponder.insertTab(_:))
                || commandSelector == #selector(NSResponder.insertBacktab(_:))
            {
                onFocusTraversal?()
                // Preserve AppKit's native next/previous key-view traversal.
                return false
            }
            return false
        }
    }
}
