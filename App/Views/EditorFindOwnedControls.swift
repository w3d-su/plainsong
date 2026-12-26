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

final class EditorFindOwnedButton: NSButton {
    var onRemovalWhileFocused: ((NSWindow) -> Void)?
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

final class EditorFindOwnedTextField: NSTextField {
    var onRemovalWhileFocused: ((NSWindow) -> Void)?
    var fieldEditorIsActive = false

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window, wasFocusedForRemoval(in: window) {
            onRemovalWhileFocused?(window)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func wasFocusedForRemoval(in window: NSWindow) -> Bool {
        holdsFocus(in: window) || (fieldEditorIsActive && window.firstResponder === window)
    }

    func holdsFocus(in window: NSWindow) -> Bool {
        window.firstResponder === self
            || (window.firstResponder as? NSTextView).map { $0.delegate === self } == true
    }
}

struct EditorFindBarButton: NSViewRepresentable {
    enum Style: Equatable {
        case push
        case disclosure(isExpanded: Bool)
    }

    let title: String
    let identifier: String
    var accessibilityLabel: String?
    var accessibilityHelp: String?
    var style: Style = .push
    var isEnabled = true
    var onRemovalWhileFocused: ((NSWindow) -> Void)?
    var onEscape: (() -> Void)?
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

    private func configure(_ button: NSButton) {
        if case let .disclosure(isExpanded) = style {
            button.state = isExpanded ? .on : .off
        } else if button.title != title {
            button.title = title
        }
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
    enum EditorFindBarViewTrace {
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
