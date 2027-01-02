import AppKit
import MarkdownCore
import SwiftUI

@MainActor
class SourceTextFieldCoordinator: NSObject, NSTextFieldDelegate {
    var text: Binding<String>

    init(text: Binding<String>) {
        self.text = text
    }

    func applyExternalText(_ value: String, to field: NSTextField) {
        guard !hasMarkedText(field), !ExactSourceText.matches(field.stringValue, value) else { return }
        field.stringValue = value
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, !hasMarkedText(field) else { return }
        publish(field.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        publish(field.stringValue)
    }

    func handleNewlineOrEscape(
        textView: NSTextView,
        commandSelector: Selector,
        onNewline: (NSWindow?) -> Void,
        onEscape: () -> Void
    ) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:))
            || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
        {
            onNewline(textView.window)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onEscape()
            return true
        }
        return false
    }

    private func hasMarkedText(_ field: NSTextField) -> Bool {
        (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    private func publish(_ value: String) {
        guard !ExactSourceText.matches(text.wrappedValue, value) else { return }
        text.wrappedValue = value
    }
}

/// The bar's push and disclosure buttons.
final class EditorFindOwnedButton: NSButton {
    var onRemovalWhileFocused: ((NSWindow) -> Void)?
    /// Escape while this button holds focus. AppKit buttons consume Escape themselves, so the
    /// bar's SwiftUI exit command cannot be relied on to see it.
    var onEscape: (() -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window, window.firstResponder === self {
            onRemovalWhileFocused?(window)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func cancelOperation(_ sender: Any?) {
        guard let onEscape else { return super.cancelOperation(sender) }
        onEscape()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let onEscape {
            onEscape()
            return
        }
        super.keyDown(with: event)
    }
}

/// The replacement field. Its field editor, not the field, is first responder while editing,
/// and a teardown removes that editor without `controlTextDidEndEditing` — so the owning
/// delegate tracks editing in `fieldEditorIsActive`, and a still-active editor whose removal
/// just resigned focus to the window counts as focused.
final class EditorFindOwnedTextField: NSTextField {
    var onRemovalWhileFocused: ((NSWindow) -> Void)?
    /// Whether this field's editor is attached. Set by the owning delegate's begin/end
    /// editing callbacks; teardown resigns the editor with no end-editing notification, so
    /// the flag is still true when this view's own removal callbacks run.
    var fieldEditorIsActive = false

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window, wasFocusedForRemoval(in: window) {
            onRemovalWhileFocused?(window)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Focused means first responder now, or an editor still attached when the teardown
    /// resigned it — that resign reaches the window with no end-editing callback, so the
    /// delegate-maintained `fieldEditorIsActive` is the only record that remains.
    private func wasFocusedForRemoval(in window: NSWindow) -> Bool {
        holdsFocus(in: window) || (fieldEditorIsActive && window.firstResponder === window)
    }

    func holdsFocus(in window: NSWindow) -> Bool {
        window.firstResponder === self
            || (window.firstResponder as? NSTextView).map { $0.delegate === self } == true
    }
}

/// An owned AppKit button for the find bar's replacement controls (Replace PR H).
///
/// AppKit rather than SwiftUI `Button`, for three reasons:
/// - Full Keyboard Access focuses and presses an `NSButton` natively, and its focus is a real
///   AppKit first responder that `EditorFindResponderSupport` can recognize as bar provenance;
/// - focusing it reports nothing to SwiftUI `FocusState`, so Tab onto **Cancel** cannot advance
///   the Replace authority generation and supersede the plan it is about to cancel;
/// - hosted tests can click the real control (`performClick`), which runs the same
///   target/action path a mouse click or a Full Keyboard Access Space press runs.
struct EditorFindBarButton: NSViewRepresentable {
    enum Style: Equatable {
        case push
        /// A native disclosure triangle; `isExpanded` drives its on/off state.
        case disclosure(isExpanded: Bool)
    }

    let title: String
    let identifier: String
    var accessibilityLabel: String?
    var accessibilityHelp: String?
    var style: Style = .push
    var isEnabled = true
    /// Focus hand-off when this button leaves its window while focused (see `EditorFindOwnedButton`).
    var onRemovalWhileFocused: ((NSWindow) -> Void)?
    var onEscape: (() -> Void)?
    /// Receives the window hosting the pressed button, so App can refuse a press in a window
    /// that is not key (a VoiceOver press on a background window's bar).
    let action: (NSWindow?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = EditorFindOwnedButton(
            title: title,
            target: context.coordinator,
            action: #selector(Coordinator.invokeAction(_:))
        )
        switch style {
        case .push:
            button.bezelStyle = .push
            button.controlSize = .regular
        case .disclosure:
            button.title = ""
            button.bezelStyle = .disclosure
            button.setButtonType(.pushOnPushOff)
        }
        button.setAccessibilityIdentifier(identifier)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        configure(button)
        Self.debugTrace("make", identifier: identifier, text: title)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        #if DEBUG
            if button.isEnabled != isEnabled {
                Self.debugTrace("update", identifier: identifier, text: "enabled=\(isEnabled)")
            }
        #endif
        context.coordinator.action = action
        configure(button)
    }

    /// The disclosure's accessibility value comes from AppKit's own `state`; only the label
    /// and help are supplied here.
    private func configure(_ button: NSButton) {
        if case let .disclosure(isExpanded) = style {
            button.state = isExpanded ? .on : .off
        } else if button.title != title {
            button.title = title
        }
        // Disabling a focused button resigns it to the window; hand focus to a surviving
        // bar control first, the same contract as removal.
        if !isEnabled, let window = button.window, window.firstResponder === button {
            (button as? EditorFindOwnedButton)?.onRemovalWhileFocused?(window)
        }
        button.isEnabled = isEnabled
        button.setAccessibilityLabel(accessibilityLabel ?? title)
        button.setAccessibilityHelp(accessibilityHelp)
        if let owned = button as? EditorFindOwnedButton {
            owned.onRemovalWhileFocused = onRemovalWhileFocused
            owned.onEscape = onEscape
        }
    }

    #if DEBUG
        /// Handoff 27c Applying-frame/Cancel diagnosis, same style as the bar label trace:
        /// mount/update/dismantle of owned bar buttons on the trace clock.
        static func dismantleNSView(_ button: NSButton, coordinator _: Coordinator) {
            debugTrace("dismantle", identifier: button.accessibilityIdentifier(), text: button.title)
        }

        private static func debugTrace(_ event: String, identifier: String, text: String) {
            EditorFindBarViewTrace.record("barButton.\(event) id=\(identifier) title=\(text)")
        }
    #else
        private static func debugTrace(_: String, identifier _: String, text _: String) {}
    #endif

    @MainActor
    final class Coordinator: NSObject {
        var action: (NSWindow?) -> Void
        init(action: @escaping (NSWindow?) -> Void) {
            self.action = action
        }

        @objc func invokeAction(_ sender: Any?) {
            action((sender as? NSView)?.window)
        }
    }
}

/// An owned AppKit status label for the replacement row: progress, result, refusal, blocked,
/// overflow, and field-error text. The text is the whole message — states are never conveyed
/// by color alone — and VoiceOver speaks it as the label's value. No accessibility label is
/// set on top, which would make VoiceOver say it twice.
struct EditorFindBarLabel: NSViewRepresentable {
    let text: String
    let identifier: String
    var isSecondary = false

    func makeNSView(context _: Context) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityIdentifier(identifier)
        configure(label)
        Self.debugTrace("make", identifier: identifier, text: text)
        return label
    }

    func updateNSView(_ label: NSTextField, context _: Context) {
        #if DEBUG
            if label.stringValue != text { Self.debugTrace("update", identifier: identifier, text: text) }
        #endif
        configure(label)
    }

    #if DEBUG
        /// Handoff 27b Applying-frame/Escape-label diagnosis: mount/update/dismantle of the
        /// owned bar labels on the trace clock. Never consulted for behavior.
        static func dismantleNSView(_ label: NSTextField, coordinator _: Void) {
            debugTrace("dismantle", identifier: label.accessibilityIdentifier(), text: label.stringValue)
        }

        private static func debugTrace(_ event: String, identifier: String, text: String) {
            EditorFindBarViewTrace.record("barLabel.\(event) id=\(identifier) text=\(text)")
        }
    #else
        private static func debugTrace(_: String, identifier _: String, text _: String) {}
    #endif

    private func configure(_ label: NSTextField) {
        if label.stringValue != text { label.stringValue = text }
        label.textColor = isSecondary ? .secondaryLabelColor : .labelColor
    }
}

#if DEBUG
    /// Handoff 27b/27c row-flake evidence: owned bar view mount/update/dismantle records on
    /// the trace clock, kept in memory and dumped only by hosted timeout diagnostics, so
    /// Debug consoles stay quiet on passing runs. `PLAINSONG_HOSTED_TRACE_STDOUT=1` mirrors
    /// each record to stdout for live reproduction work. Never consulted for behavior.
    enum EditorFindBarViewTrace {
        /// Written and read only from main-actor contexts (SwiftUI view lifecycle and hosted
        /// timeout diagnostics); nonisolated-unsafe so the DEBUG-only buffer needs no lock.
        private(set) nonisolated(unsafe) static var entries: [String] = []

        static func record(_ entry: String) {
            let milliseconds = Int(ProcessInfo.processInfo.systemUptime * 1000)
            let line = "+\(milliseconds)ms \(entry)"
            if entries.count >= 128 { entries.removeFirst(entries.count - 127) }
            entries.append(line)
            if ProcessInfo.processInfo.environment["PLAINSONG_HOSTED_TRACE_STDOUT"] == "1" {
                print("REPLTRACE \(line)")
            }
        }
    }
#endif
