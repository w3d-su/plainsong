import AppKit
import Combine
import SwiftUI

@MainActor
final class WindowKeyStateTracker: ObservableObject {
    @Published private(set) var keyEpoch: UInt64 = 0
    @Published private(set) var searchFieldMountEpoch: UInt64 = 0
    private(set) weak var window: NSWindow?
    private(set) weak var boundSearchField: NSTextField?
    private var keyObservation: WindowKeyStateObservation?

    var isKeyWindow: Bool {
        window?.isKeyWindow == true
    }

    func attach(to window: NSWindow?) {
        guard self.window !== window else {
            refreshBoundSearchFieldIfNeeded()
            return
        }
        keyObservation = nil
        self.window = window
        boundSearchField = nil
        if let window {
            keyObservation = WindowKeyStateObservation(window: window) { [weak self] in
                self?.keyEpoch &+= 1
            }
            publishKeyEpochChange()
            refreshBoundSearchFieldIfNeeded()
        } else {
            publishKeyEpochChange()
        }
    }

    private func publishKeyEpochChange() {
        Task { @MainActor [weak self] in self?.keyEpoch &+= 1 }
    }

    func bindSearchField(_ field: NSTextField) {
        WorkspaceSearchFieldFocus.stampSearchFieldIdentity(on: field)
        noteIdentifierMatchedField(field)
    }

    func noteIdentifierMatchedField(_ field: NSTextField) {
        guard WorkspaceSearchFieldFocus.matchesSearchField(field), boundSearchField !== field else { return }
        boundSearchField = field
        Task { @MainActor [weak self] in self?.searchFieldMountEpoch &+= 1 }
    }

    func resolvedSearchField() -> NSTextField? {
        if let boundSearchField, boundSearchField.window != nil,
           WorkspaceSearchFieldFocus.matchesSearchField(boundSearchField)
        { return boundSearchField }
        return WorkspaceSearchFieldFocus.findSearchTextField(in: window?.contentView)
    }

    func refreshBoundSearchFieldIfNeeded() {
        if let boundSearchField, boundSearchField.window != nil,
           WorkspaceSearchFieldFocus.matchesSearchField(boundSearchField)
        { return }
        boundSearchField = nil
        if let found = WorkspaceSearchFieldFocus.findSearchTextField(in: window?.contentView) {
            noteIdentifierMatchedField(found)
        }
    }
}

private final class WindowKeyStateObservation {
    private let tokens: [NSObjectProtocol]

    @MainActor
    init(window: NSWindow, onChange: @escaping @MainActor @Sendable () -> Void) {
        tokens = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in
                Task { @MainActor in onChange() }
            }
        }
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

struct WindowKeyStateReader: NSViewRepresentable {
    @ObservedObject var tracker: WindowKeyStateTracker

    func makeNSView(context _: Context) -> WindowKeyStateProbeView {
        let view = WindowKeyStateProbeView()
        view.tracker = tracker
        return view
    }

    func updateNSView(_ nsView: WindowKeyStateProbeView, context _: Context) {
        nsView.tracker = tracker
        if let window = nsView.window { tracker.attach(to: window) }
    }
}

final class WindowKeyStateProbeView: NSView {
    weak var tracker: WindowKeyStateTracker?
    override var intrinsicContentSize: NSSize {
        .zero
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        publishHostState()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        publishHostState()
    }

    override func layout() {
        super.layout()
        publishHostState()
    }

    private func publishHostState() {
        let window = window
        let tracker = tracker
        Task { @MainActor in
            tracker?.attach(to: window)
            tracker?.refreshBoundSearchFieldIfNeeded()
        }
    }
}

@MainActor
enum WorkspaceSearchFieldFocus {
    static let accessibilityLabel = "Search in workspace"
    static let placeholder = "Search in workspace"
    nonisolated static let accessibilityIdentifier = "plainsong.workspaceSearch.queryField"

    static func matchesSearchField(_ textField: NSTextField) -> Bool {
        textField.accessibilityIdentifier() == accessibilityIdentifier
    }

    static func stampSearchFieldIdentity(on textField: NSTextField) {
        if textField.accessibilityIdentifier() != accessibilityIdentifier {
            textField.setAccessibilityIdentifier(accessibilityIdentifier)
        }
    }

    static func findSearchTextField(in root: NSView?) -> NSTextField? {
        guard let root else { return nil }
        if let field = root as? NSTextField, matchesSearchField(field) { return field }
        for subview in root.subviews {
            if let found = findSearchTextField(in: subview) { return found }
        }
        return nil
    }

    static func isSearchFieldFirstResponder(in window: NSWindow, expectedField: NSTextField? = nil) -> Bool {
        guard let field = expectedField ?? findSearchTextField(in: window.contentView),
              matchesSearchField(field),
              let first = window.firstResponder
        else { return false }
        if let textField = first as? NSTextField { return textField === field }
        if let textView = first as? NSTextView, textView.isFieldEditor { return field.currentEditor() === textView }
        return false
    }

    @discardableResult
    static func makeSearchFieldFirstResponder(in window: NSWindow, preferredField: NSTextField? = nil) -> Bool {
        guard let field = preferredField ?? findSearchTextField(in: window.contentView),
              matchesSearchField(field)
        else { return false }
        window.makeFirstResponder(nil)
        return window.makeFirstResponder(field)
    }
}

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
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.onMoveDownToResults = onMoveDownToResults
        coordinator.onEscapeToEditor = onEscapeToEditor
        coordinator.onFocusTraversal = onFocusTraversal
        coordinator.applyExternalText(text, to: field)
        field.isEditable = isEnabled
        field.placeholderString = WorkspaceSearchFieldFocus.placeholder
        WorkspaceSearchFieldFocus.stampSearchFieldIdentity(on: field)
        if let window = field.window { windowKeyState.attach(to: window) }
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

        func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.moveDown(_:)), let onMoveDownToResults {
                onMoveDownToResults()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let onEscapeToEditor {
                onEscapeToEditor()
                return true
            }
            if commandSelector == #selector(NSResponder.insertTab(_:))
                || commandSelector == #selector(NSResponder.insertBacktab(_:))
            {
                onFocusTraversal?()
            }
            return false
        }
    }
}

@MainActor
final class WorkspaceSearchKeyRouterController: ObservableObject {
    fileprivate weak var view: WorkspaceSearchKeyRouterView?

    var isFirstResponder: Bool {
        guard let view else { return false }
        return view.window?.firstResponder === view
    }

    func requestFocus() -> Bool {
        guard let view, let window = view.window else { return false }
        return window.makeFirstResponder(view) && window.firstResponder === view
    }
}

enum WorkspaceSearchResultsKeyCommand {
    case moveUp, moveDown, activate, escape
}

struct WorkspaceSearchResultsKeyRouterReader: NSViewRepresentable {
    @ObservedObject var controller: WorkspaceSearchKeyRouterController
    let onCommand: (WorkspaceSearchResultsKeyCommand) -> Void
    let onFocusTraversal: () -> Void

    func makeNSView(context _: Context) -> WorkspaceSearchKeyRouterView {
        let view = WorkspaceSearchKeyRouterView()
        view.onCommand = onCommand
        view.onFocusTraversal = onFocusTraversal
        controller.view = view
        return view
    }

    func updateNSView(_ view: WorkspaceSearchKeyRouterView, context _: Context) {
        view.onCommand = onCommand
        view.onFocusTraversal = onFocusTraversal
        controller.view = view
    }
}

final class WorkspaceSearchKeyRouterView: NSView {
    var onCommand: ((WorkspaceSearchResultsKeyCommand) -> Void)?
    var onFocusTraversal: (() -> Void)?

    override var acceptsFirstResponder: Bool {
        true
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func moveUp(_: Any?) {
        onCommand?(.moveUp)
    }

    override func moveDown(_: Any?) {
        onCommand?(.moveDown)
    }

    override func insertNewline(_: Any?) {
        onCommand?(.activate)
    }

    override func cancelOperation(_: Any?) {
        onCommand?(.escape)
    }

    override func insertTab(_: Any?) {
        onFocusTraversal?()
        window?.selectNextKeyView(self)
    }

    override func insertBacktab(_: Any?) {
        onFocusTraversal?()
        window?.selectPreviousKeyView(self)
    }
}
