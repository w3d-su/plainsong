import AppKit
import SwiftUI

@MainActor
// swiftlint:disable:next function_parameter_count
private func configureRoundedFindField(
    _ field: NSTextField,
    placeholder: String,
    label: String,
    identifier: String,
    delegate: any NSTextFieldDelegate,
    isEditable: Bool
) {
    field.isBordered = true
    field.isBezeled = true
    field.bezelStyle = .roundedBezel
    field.drawsBackground = true
    field.focusRingType = .default
    field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    field.placeholderString = placeholder
    field.setAccessibilityLabel(label)
    field.setAccessibilityIdentifier(identifier)
    field.delegate = delegate
    field.isEditable = isEditable
    field.isSelectable = true
}

/// Owned AppKit query field for in-document find (not SwiftUI `FocusState`).
///
/// Focus apply is **key-window only** and settled against the App-owned receipt in
/// `EditorFindUIState`. The retry loop re-reads that receipt plus live key-window state on
/// every iteration and consumes a token only after this field is the real first responder,
/// so a remounted bar can never replay a spent request.
struct EditorFindQueryField: NSViewRepresentable {
    @Binding var text: String
    var focusRequestID: UInt64
    var isEnabled: Bool
    /// Live arbitration inputs; read fresh inside the retry loop, never captured.
    var readFocusSnapshot: () -> EditorFindUIState.FocusSnapshot
    /// Advances the shared applied receipt. Only called after key-window first-responder proof.
    var markFocusApplied: (UInt64) -> Void
    /// Advances the shared select-all receipt. Only called after this field performed it.
    var markSelectAllApplied: (UInt64) -> Void
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onReplaceOwnerMount: (NSTextField) -> Void = { _ in }
    var onReplaceOwnerUnmount: (NSTextField) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            readFocusSnapshot: readFocusSnapshot,
            markFocusApplied: markFocusApplied,
            markSelectAllApplied: markSelectAllApplied,
            onSubmit: onSubmit,
            onEscape: onEscape
        )
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        configureRoundedFindField(
            field,
            placeholder: EditorFindAccessibility.queryFieldPlaceholder,
            label: EditorFindAccessibility.queryFieldLabel,
            identifier: EditorFindAccessibility.queryField,
            delegate: context.coordinator,
            isEditable: isEnabled
        )
        context.coordinator.field = field
        context.coordinator.onReplaceOwnerUnmount = onReplaceOwnerUnmount
        onReplaceOwnerMount(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.field = field
        coordinator.onSubmit = onSubmit
        coordinator.onEscape = onEscape
        coordinator.readFocusSnapshot = readFocusSnapshot
        coordinator.markFocusApplied = markFocusApplied
        coordinator.markSelectAllApplied = markSelectAllApplied
        coordinator.applyExternalText(text, to: field)
        field.isEditable = isEnabled
        field.setAccessibilityIdentifier(EditorFindAccessibility.queryField)

        let snapshot = readFocusSnapshot()
        if EditorFindFocusArbitration.shouldKeepRetrying(requestID: focusRequestID, snapshot: snapshot) {
            // The field may not be in a key window yet (first ⌘F mounts the bar in the same
            // turn), so this schedules a bounded retry instead of one async attempt.
            coordinator.scheduleFocusAttempt(requestID: focusRequestID)
        } else {
            coordinator.cancelFocusAttempt()
            coordinator.applySelectAllIfAlreadyFocused(snapshot: snapshot)
        }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.onReplaceOwnerUnmount(field)
        coordinator.cancelFocusAttempt()
    }

    @MainActor
    final class Coordinator: SourceTextFieldCoordinator {
        var readFocusSnapshot: () -> EditorFindUIState.FocusSnapshot
        var markFocusApplied: (UInt64) -> Void
        var markSelectAllApplied: (UInt64) -> Void
        var onSubmit: () -> Void
        var onEscape: () -> Void
        var onReplaceOwnerUnmount: (NSTextField) -> Void = { _ in }
        weak var field: NSTextField?
        private var focusTask: Task<Void, Never>?
        private var focusTaskRequestID: UInt64?

        init(
            text: Binding<String>,
            readFocusSnapshot: @escaping () -> EditorFindUIState.FocusSnapshot,
            markFocusApplied: @escaping (UInt64) -> Void,
            markSelectAllApplied: @escaping (UInt64) -> Void,
            onSubmit: @escaping () -> Void,
            onEscape: @escaping () -> Void
        ) {
            self.readFocusSnapshot = readFocusSnapshot
            self.markFocusApplied = markFocusApplied
            self.markSelectAllApplied = markSelectAllApplied
            self.onSubmit = onSubmit
            self.onEscape = onEscape
            super.init(text: text)
        }

        deinit { focusTask?.cancel() }

        func cancelFocusAttempt() {
            focusTask?.cancel()
            focusTask = nil
            focusTaskRequestID = nil
        }

        func scheduleFocusAttempt(requestID: UInt64) {
            guard focusTaskRequestID != requestID || focusTask == nil else { return }
            focusTask?.cancel()
            focusTaskRequestID = requestID
            focusTask = Task { @MainActor [weak self] in
                await self?.runFocusAttempt(requestID: requestID)
                if !Task.isCancelled, let self, focusTaskRequestID == requestID {
                    focusTask = nil
                    focusTaskRequestID = nil
                }
            }
        }

        private func runFocusAttempt(requestID: UInt64) async {
            await AppKitFocusCoordinator.settle(observeWindow: field?.window) { [weak self] in
                guard let self else { return .done }
                let snapshot = readFocusSnapshot()
                guard EditorFindFocusArbitration.shouldKeepRetrying(requestID: requestID, snapshot: snapshot) else {
                    return .done
                }
                return applyFocusIfEligible(requestID: requestID, snapshot: snapshot) ? .done : .retry
            }
        }

        /// Returns `true` once the shared receipt was advanced for `requestID`.
        @discardableResult
        func applyFocusIfEligible(requestID: UInt64, snapshot: EditorFindUIState.FocusSnapshot) -> Bool {
            guard let field, let window = field.window,
                  EditorFindFocusArbitration.shouldApplyFocus(
                      requestID: requestID, appliedID: snapshot.appliedID,
                      supersededID: snapshot.supersededID, isKeyWindow: window.isKeyWindow
                  ),
                  window.makeFirstResponder(field),
                  isFirstResponder(field, in: window)
            else { return false }
            // Re-read after `makeFirstResponder`: responder callbacks may have changed the receipt.
            let settled = readFocusSnapshot()
            guard EditorFindFocusArbitration.shouldApplyFocus(
                requestID: requestID, appliedID: settled.appliedID,
                supersededID: settled.supersededID, isKeyWindow: window.isKeyWindow
            ) else { return false }
            markFocusApplied(requestID)
            applySelectAll(snapshot: settled, field: field)
            return true
        }

        /// ⌘F on an already-focused field only needs the select-all half.
        func applySelectAllIfAlreadyFocused(snapshot: EditorFindUIState.FocusSnapshot) {
            guard snapshot.isBarVisible, snapshot.requestID == snapshot.appliedID,
                  let field, let window = field.window, window.isKeyWindow, isFirstResponder(field, in: window)
            else { return }
            applySelectAll(snapshot: snapshot, field: field)
        }

        /// Select-all is gated on the **App-owned** receipt, not a coordinator-local one:
        /// a remounted bar's coordinator starts at zero, so a local receipt would replay a
        /// spent select-all on its first binding update and the next keystroke would replace
        /// the whole query.
        private func applySelectAll(snapshot: EditorFindUIState.FocusSnapshot, field: NSTextField) {
            let requestID = snapshot.selectAllRequestID
            guard requestID > 0, requestID > snapshot.selectAllAppliedID, let editor = field.currentEditor() else {
                return
            }
            editor.selectAll(nil)
            markSelectAllApplied(requestID)
        }

        private func isFirstResponder(_ field: NSTextField, in window: NSWindow) -> Bool {
            guard let responder = window.firstResponder else { return false }
            return responder === field || responder === field.currentEditor()
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            handleNewlineOrEscape(
                textView: textView, commandSelector: commandSelector,
                onNewline: { _ in onSubmit() }, onEscape: onEscape
            )
        }
    }
}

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
        configureRoundedFindField(
            field,
            placeholder: EditorFindAccessibility.replacementFieldPlaceholder,
            label: EditorFindAccessibility.replacementFieldLabel,
            identifier: EditorFindAccessibility.replacementField,
            delegate: context.coordinator,
            isEditable: true
        )
        field.lineBreakMode = .byClipping
        field.cell?.wraps = false
        field.cell?.isScrollable = true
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
        if field.accessibilityHelp() != errorText { field.setAccessibilityHelp(errorText) }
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

        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? EditorFindOwnedTextField)?.fieldEditorIsActive = true
        }

        override func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? EditorFindOwnedTextField)?.fieldEditorIsActive = false
            super.controlTextDidEndEditing(notification)
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            handleNewlineOrEscape(
                textView: textView, commandSelector: commandSelector,
                onNewline: onSubmit, onEscape: onEscape
            )
        }
    }
}
