import AppKit
import MarkdownCore
import SwiftUI

private func traceFindBarView(_ entry: @autoclosure () -> String) {
    #if DEBUG
        EditorFindBarViewTrace.record(entry())
    #endif
}

@MainActor
class SourceTextFieldCoordinator: NSObject, NSTextFieldDelegate {
    var text: Binding<String>
    init(text: Binding<String>) {
        self.text = text
    }

    func applyExternalText(_ value: String, to field: NSTextField) {
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           !ExactSourceText.matches(field.stringValue, value) { field.stringValue = value }
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField,
           (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           !ExactSourceText.matches(text.wrappedValue, field.stringValue) { text.wrappedValue = field.stringValue }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField,
           !ExactSourceText.matches(text.wrappedValue, field.stringValue) { text.wrappedValue = field.stringValue }
    }

    func handleNewlineOrEscape(
        textView: NSTextView, commandSelector: Selector, onNewline: (NSWindow?) -> Void, onEscape: () -> Void
    ) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:))
            || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
        { onNewline(textView.window); return true }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { onEscape(); return true }
        return false
    }
}

@MainActor
private func configureRoundedFindField(
    _ field: NSTextField, placeholder: String, label: String, identifier: String, delegate: any NSTextFieldDelegate
) {
    field.isBordered = true; field.isBezeled = true; field.bezelStyle = .roundedBezel; field.drawsBackground = true
    field.focusRingType = .default; field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    field.placeholderString = placeholder; field.setAccessibilityLabel(label); field
        .setAccessibilityIdentifier(identifier)
    field.delegate = delegate; field.isSelectable = true
}

private final class EditorFindOwnedButton: NSButton {
    var onRemovalWhileFocused: ((NSWindow) -> Void)?; var onEscape: (() -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window, window.firstResponder === self { onRemovalWhileFocused?(window) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func cancelOperation(_ sender: Any?) {
        if let onEscape { onEscape() } else { super.cancelOperation(sender) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let onEscape { onEscape() } else { super.keyDown(with: event) }
    }
}

private final class EditorFindOwnedTextField: NSTextField {
    var onRemovalWhileFocused: ((NSWindow) -> Void)?; var fieldEditorIsActive = false

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window,
           window.firstResponder === self
           || (window.firstResponder as? NSTextView).map({ $0.delegate === self }) == true
           || (fieldEditorIsActive && window.firstResponder === window)
        { onRemovalWhileFocused?(window) }
        super.viewWillMove(toWindow: newWindow)
    }
}

struct EditorFindBarButton: NSViewRepresentable {
    enum Style: Equatable { case push, disclosure(isExpanded: Bool) }
    let title, identifier: String; var accessibilityLabel: String?; var accessibilityHelp: String?
    var style: Style = .push; var isEnabled = true
    var onRemovalWhileFocused: ((NSWindow) -> Void)?; var onEscape: (() -> Void)?
    let action: (NSWindow?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeNSView(context: Context) -> NSButton {
        let btn = EditorFindOwnedButton(
            title: title, target: context.coordinator, action: #selector(Coordinator.invokeAction(_:))
        )
        if case .disclosure = style {
            btn.title = ""; btn.bezelStyle = .disclosure; btn.setButtonType(.pushOnPushOff)
        } else { btn.bezelStyle = .push; btn.controlSize = .regular }
        btn.setAccessibilityIdentifier(identifier); btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        configure(btn); traceFindBarView("barButton.make id=\(identifier) title=\(title)"); return btn
    }

    func updateNSView(_ btn: NSButton, context: Context) {
        if btn.isEnabled != isEnabled {
            traceFindBarView("barButton.update id=\(identifier) title=enabled=\(isEnabled)")
        }
        context.coordinator.action = action; configure(btn)
    }

    private func configure(_ btn: NSButton) {
        if case let .disclosure(expanded) = style {
            btn.state = expanded ? .on : .off
        } else if btn.title != title { btn.title = title }
        if !isEnabled, let win = btn.window, win.firstResponder === btn {
            (btn as? EditorFindOwnedButton)?.onRemovalWhileFocused?(win)
        }
        btn.isEnabled = isEnabled; btn.setAccessibilityLabel(accessibilityLabel ?? title)
        btn.setAccessibilityHelp(accessibilityHelp)
        if let owned = btn as? EditorFindOwnedButton {
            owned.onRemovalWhileFocused = onRemovalWhileFocused; owned.onEscape = onEscape
        }
    }

    #if DEBUG
        static func dismantleNSView(_ btn: NSButton, coordinator _: Coordinator) {
            traceFindBarView("barButton.dismantle id=\(btn.accessibilityIdentifier()) title=\(btn.title)")
        }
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
    let text, identifier: String; var isSecondary = false

    func makeNSView(context _: Context) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize); lbl.lineBreakMode = .byTruncatingTail
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lbl.setAccessibilityIdentifier(identifier); lbl.textColor = isSecondary ? .secondaryLabelColor : .labelColor
        traceFindBarView("barLabel.make id=\(identifier) text=\(text)"); return lbl
    }

    func updateNSView(_ lbl: NSTextField, context _: Context) {
        if lbl.stringValue != text {
            traceFindBarView("barLabel.update id=\(identifier) text=\(text)"); lbl.stringValue = text
        }
        lbl.textColor = isSecondary ? .secondaryLabelColor : .labelColor
    }

    #if DEBUG
        static func dismantleNSView(_ lbl: NSTextField, coordinator _: Void) {
            traceFindBarView("barLabel.dismantle id=\(lbl.accessibilityIdentifier()) text=\(lbl.stringValue)")
        }
    #endif
}

struct EditorFindQueryField: NSViewRepresentable {
    @Binding var text: String
    var focusRequestID: UInt64; var isEnabled: Bool; var readFocusSnapshot: () -> EditorFindUIState.FocusSnapshot
    var markFocusApplied, markSelectAllApplied: (UInt64) -> Void; var onSubmit, onEscape: () -> Void
    var onReplaceOwnerMount: (NSTextField) -> Void = { _ in }, onReplaceOwnerUnmount: (NSTextField) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, readFocusSnapshot: readFocusSnapshot, markFocusApplied: markFocusApplied,
                    markSelectAllApplied: markSelectAllApplied, onSubmit: onSubmit, onEscape: onEscape)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text), acc = EditorFindAccessibility.self
        configureRoundedFindField(field, placeholder: acc.queryFieldPlaceholder, label: acc.queryFieldLabel,
                                  identifier: acc.queryField, delegate: context.coordinator)
        field.isEditable = isEnabled; context.coordinator.field = field
        context.coordinator.onReplaceOwnerUnmount = onReplaceOwnerUnmount; onReplaceOwnerMount(field); return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coord = context.coordinator
        coord.text = $text; coord.field = field; coord.onSubmit = onSubmit; coord.onEscape = onEscape
        coord.readFocusSnapshot = readFocusSnapshot; coord.markFocusApplied = markFocusApplied
        coord.markSelectAllApplied = markSelectAllApplied; coord.applyExternalText(text, to: field)
        field.isEditable = isEnabled; field.setAccessibilityIdentifier(EditorFindAccessibility.queryField)
        let snap = readFocusSnapshot()
        if EditorFindFocusArbitration.shouldKeepRetrying(requestID: focusRequestID, snapshot: snap) {
            coord.scheduleFocusAttempt(requestID: focusRequestID)
        } else { coord.cancelFocusAttempt(); coord.applySelectAllIfAlreadyFocused(snapshot: snap) }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.onReplaceOwnerUnmount(field); coordinator.cancelFocusAttempt()
    }

    @MainActor
    final class Coordinator: SourceTextFieldCoordinator {
        var readFocusSnapshot: () -> EditorFindUIState.FocusSnapshot
        var markFocusApplied, markSelectAllApplied: (UInt64) -> Void; var onSubmit, onEscape: () -> Void
        var onReplaceOwnerUnmount: (NSTextField) -> Void = { _ in }; weak var field: NSTextField?
        private var focusTask: Task<Void, Never>?, focusTaskRequestID: UInt64?

        init(
            text: Binding<String>, readFocusSnapshot: @escaping () -> EditorFindUIState.FocusSnapshot,
            markFocusApplied: @escaping (UInt64) -> Void, markSelectAllApplied: @escaping (UInt64) -> Void,
            onSubmit: @escaping () -> Void, onEscape: @escaping () -> Void
        ) {
            self.readFocusSnapshot = readFocusSnapshot; self.markFocusApplied = markFocusApplied
            self.markSelectAllApplied = markSelectAllApplied; self.onSubmit = onSubmit; self.onEscape = onEscape
            super.init(text: text)
        }

        deinit { focusTask?.cancel() }
        func cancelFocusAttempt() {
            focusTask?.cancel(); focusTask = nil; focusTaskRequestID = nil
        }

        func scheduleFocusAttempt(requestID: UInt64) {
            guard focusTaskRequestID != requestID || focusTask == nil else { return }
            focusTask?.cancel(); focusTaskRequestID = requestID
            focusTask = Task { @MainActor [weak self] in
                await AppKitFocusCoordinator.settle(observeWindow: self?.field?.window) { [weak self] in
                    guard let self else { return .done }
                    let snap = readFocusSnapshot()
                    guard EditorFindFocusArbitration.shouldKeepRetrying(requestID: requestID, snapshot: snap) else {
                        return .done
                    }
                    return applyFocusIfEligible(requestID: requestID, snapshot: snap) ? .done : .retry
                }
                if !Task.isCancelled, let self, focusTaskRequestID == requestID {
                    focusTask = nil; focusTaskRequestID = nil
                }
            }
        }

        @discardableResult
        func applyFocusIfEligible(requestID: UInt64, snapshot: EditorFindUIState.FocusSnapshot) -> Bool {
            guard let field, let win = field.window,
                  EditorFindFocusArbitration.shouldApplyFocus(requestID: requestID, appliedID: snapshot.appliedID,
                                                              supersededID: snapshot.supersededID,
                                                              isKeyWindow: win.isKeyWindow),
                  win.makeFirstResponder(field),
                  win.firstResponder.map({ $0 === field || $0 === field.currentEditor() }) == true else { return false }
            let settled = readFocusSnapshot()
            guard EditorFindFocusArbitration.shouldApplyFocus(requestID: requestID, appliedID: settled.appliedID,
                                                              supersededID: settled.supersededID,
                                                              isKeyWindow: win.isKeyWindow) else { return false }
            markFocusApplied(requestID); selectAllIfPending(settled, field: field); return true
        }

        func applySelectAllIfAlreadyFocused(snapshot: EditorFindUIState.FocusSnapshot) {
            guard snapshot.isBarVisible, snapshot.requestID == snapshot.appliedID,
                  let field, let win = field.window, win.isKeyWindow,
                  win.firstResponder.map({ $0 === field || $0 === field.currentEditor() }) == true else { return }
            selectAllIfPending(snapshot, field: field)
        }

        private func selectAllIfPending(_ snap: EditorFindUIState.FocusSnapshot, field: NSTextField) {
            let req = snap.selectAllRequestID
            if req > 0, req > snap.selectAllAppliedID, let ed = field.currentEditor() {
                ed.selectAll(nil); markSelectAllApplied(req)
            }
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy cmd: Selector) -> Bool {
            handleNewlineOrEscape(textView: textView, commandSelector: cmd, onNewline: { _ in onSubmit() },
                                  onEscape: onEscape)
        }
    }
}

struct EditorReplaceField: NSViewRepresentable {
    @Binding var text: String
    var errorText: String?; var onSubmit: (NSWindow?) -> Void; var onEscape: () -> Void
    var onOwnerMount, onOwnerUnmount: (NSTextField) -> Void; var onRemovalWhileFocused: (NSWindow) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit, onEscape: onEscape)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = EditorFindOwnedTextField(string: text), acc = EditorFindAccessibility.self
        configureRoundedFindField(field, placeholder: acc.replacementFieldPlaceholder,
                                  label: acc.replacementFieldLabel, identifier: acc.replacementField,
                                  delegate: context.coordinator)
        field.isEditable = true; field.lineBreakMode = .byClipping; field.cell?.wraps = false
        field.cell?.isScrollable = true; context.coordinator.onOwnerUnmount = onOwnerUnmount
        field.onRemovalWhileFocused = onRemovalWhileFocused; field.setAccessibilityHelp(errorText)
        onOwnerMount(field); return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coord = context.coordinator; coord.text = $text; coord.onSubmit = onSubmit; coord.onEscape = onEscape
        (field as? EditorFindOwnedTextField)?.onRemovalWhileFocused = onRemovalWhileFocused
        if field.accessibilityHelp() != errorText { field.setAccessibilityHelp(errorText) }
        coord.applyExternalText(text, to: field)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.onOwnerUnmount(field)
    }

    @MainActor
    final class Coordinator: SourceTextFieldCoordinator {
        var onSubmit: (NSWindow?) -> Void; var onEscape: () -> Void
        var onOwnerUnmount: (NSTextField) -> Void = { _ in }

        init(text: Binding<String>, onSubmit: @escaping (NSWindow?) -> Void, onEscape: @escaping () -> Void) {
            self.onSubmit = onSubmit; self.onEscape = onEscape; super.init(text: text)
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? EditorFindOwnedTextField)?.fieldEditorIsActive = true
        }

        override func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? EditorFindOwnedTextField)?.fieldEditorIsActive = false
            super.controlTextDidEndEditing(notification)
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy cmd: Selector) -> Bool {
            handleNewlineOrEscape(textView: textView, commandSelector: cmd, onNewline: onSubmit, onEscape: onEscape)
        }
    }
}

#if DEBUG
    enum EditorFindBarViewTrace {
        private(set) nonisolated(unsafe) static var entries: [String] = []

        static func record(_ entry: String) {
            let line = "+\(Int(ProcessInfo.processInfo.systemUptime * 1000))ms \(entry)"
            if entries.count >= 128 { entries.removeFirst(entries.count - 127) }; entries.append(line)
            if ProcessInfo.processInfo.environment["PLAINSONG_HOSTED_TRACE_STDOUT"] == "1" {
                print("REPLTRACE \(line)")
            }
        }
    }
#endif
