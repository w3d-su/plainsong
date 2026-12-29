import AppKit
import Combine
import EditorKit
import SwiftUI

@MainActor
enum WorkspaceSearchFieldFocus {
    static let accessibilityLabel = "Search in workspace", placeholder = "Search in workspace"
    nonisolated static let accessibilityIdentifier = "plainsong.workspaceSearch.queryField"

    static func matchesSearchField(_ textField: NSTextField) -> Bool {
        textField.accessibilityIdentifier() == accessibilityIdentifier
    }

    static func findSearchTextField(in root: NSView?) -> NSTextField? {
        root?.firstSubview { ($0 as? NSTextField).map(matchesSearchField) == true } as? NSTextField
    }

    static func isSearchFieldFirstResponder(in window: NSWindow, expectedField: NSTextField? = nil) -> Bool {
        guard let field = expectedField ?? findSearchTextField(in: window.contentView),
              matchesSearchField(field), let first = window.firstResponder else { return false }
        if let tf = first as? NSTextField { return tf === field }
        return (first as? NSTextView).map { $0.isFieldEditor && field.currentEditor() === $0 } ?? false
    }
}

struct WorkspaceSearchQueryField: NSViewRepresentable {
    @Binding var text: String; @ObservedObject var windowKeyState: WindowKeyStateTracker
    var isEnabled: Bool; var onMoveDownToResults: (() -> Void)?; var onEscapeToEditor: (() -> Void)?
    var onFocusTraversal: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text, onMoveDownToResults: onMoveDownToResults,
            onEscapeToEditor: onEscapeToEditor, onFocusTraversal: onFocusTraversal
        )
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text), focus = WorkspaceSearchFieldFocus.self
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .default
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize); field.placeholderString = focus.placeholder
        field.setAccessibilityLabel(focus.accessibilityLabel); field
            .setAccessibilityIdentifier(focus.accessibilityIdentifier)
        field.delegate = context.coordinator; field.isEditable = isEnabled; field.isSelectable = true; return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coord = context.coordinator
        coord.text = $text; coord.onMoveDownToResults = onMoveDownToResults
        coord.onEscapeToEditor = onEscapeToEditor; coord.onFocusTraversal = onFocusTraversal
        coord.applyExternalText(text, to: field)
        field.isEditable = isEnabled; field.placeholderString = WorkspaceSearchFieldFocus.placeholder
        if let win = field.window { windowKeyState.attach(to: win) }
        windowKeyState.bindSearchField(field)
    }

    @MainActor
    final class Coordinator: SourceTextFieldCoordinator {
        var onMoveDownToResults, onEscapeToEditor, onFocusTraversal: (() -> Void)?

        init(
            text: Binding<String>, onMoveDownToResults: (() -> Void)?,
            onEscapeToEditor: (() -> Void)?, onFocusTraversal: (() -> Void)?
        ) {
            self.onMoveDownToResults = onMoveDownToResults; self.onEscapeToEditor = onEscapeToEditor
            self.onFocusTraversal = onFocusTraversal; super.init(text: text)
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy cmd: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if cmd == #selector(NSResponder.moveDown(_:)), let cb = onMoveDownToResults { cb(); return true }
            if cmd == #selector(NSResponder.cancelOperation(_:)), let cb = onEscapeToEditor { cb(); return true }
            if cmd == #selector(NSResponder.insertTab(_:)) || cmd == #selector(NSResponder.insertBacktab(_:)) {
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
        view.map { $0.window?.firstResponder === $0 } ?? false
    }

    func requestFocus() -> Bool {
        guard let view, let win = view.window else { return false }
        return win.makeFirstResponder(view) && win.firstResponder === view
    }
}

enum WorkspaceSearchResultsKeyCommand { case moveUp, moveDown, activate, escape }

struct WorkspaceSearchResultsKeyRouterReader: NSViewRepresentable {
    @ObservedObject var controller: WorkspaceSearchKeyRouterController
    let onCommand: (WorkspaceSearchResultsKeyCommand) -> Void; let onFocusTraversal: () -> Void

    func makeNSView(context _: Context) -> WorkspaceSearchKeyRouterView {
        let view = WorkspaceSearchKeyRouterView()
        view.onCommand = onCommand; view.onFocusTraversal = onFocusTraversal; controller.view = view; return view
    }

    func updateNSView(_ view: WorkspaceSearchKeyRouterView, context _: Context) {
        view.onCommand = onCommand; view.onFocusTraversal = onFocusTraversal; controller.view = view
    }
}

final class WorkspaceSearchKeyRouterView: NSView {
    var onCommand: ((WorkspaceSearchResultsKeyCommand) -> Void)?; var onFocusTraversal: (() -> Void)?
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
        onFocusTraversal?(); window?.selectNextKeyView(self)
    }

    override func insertBacktab(_: Any?) {
        onFocusTraversal?(); window?.selectPreviousKeyView(self)
    }
}

@MainActor
enum WorkspaceSearchFocusAttemptLoop {
    static func run(appState: AppState, tracker: WindowKeyStateTracker, attemptID: UInt64, force: Bool) async {
        let isPending: () -> Bool = {
            let ui = appState.windowState.workspaceSearchUI
            return ui.focusRequestID == attemptID && WorkspaceSearchFocusArbitration.shouldApplyFocus(
                requestID: attemptID, appliedID: ui.focusAppliedID, supersededID: ui.focusSupersededID,
                isKeyWindow: true
            )
        }
        var streak = 0
        await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
            guard appState.isWorkspaceSearchFocusKeyWindow(tracker.window) else { streak = 0; return .retry }
            if !force, !isPending() { return .done }
            tracker.refreshBoundSearchFieldIfNeeded()
            guard let win = tracker.window else { streak = 0; return .retry }
            let field = tracker.resolvedSearchField()
            if !WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(in: win, expectedField: field),
               let target = field ?? WorkspaceSearchFieldFocus.findSearchTextField(in: win.contentView),
               WorkspaceSearchFieldFocus.matchesSearchField(target),
               appState.isWorkspaceSearchFocusKeyWindow(tracker.window)
            { win.makeFirstResponder(nil); _ = win.makeFirstResponder(target) }
            guard WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(
                in: win, expectedField: tracker.resolvedSearchField()
            ), appState.isWorkspaceSearchFocusKeyWindow(tracker.window) else { streak = 0; return .retry }
            if force { streak += 1; return streak >= 3 ? .done : .retry }
            if isPending() { appState.markWorkspaceSearchFocusApplied(attemptID) }
            return .done
        }
    }

    static func restoreResultsAfterActivation(
        tracker: WindowKeyStateTracker, keyRouter: WorkspaceSearchKeyRouterController,
        isCurrent: @escaping @MainActor () -> Bool, onClaimResultsFocus: @escaping @MainActor () -> Void
    ) async -> Bool {
        guard isCurrent() else { return false }
        if tracker.window?.containsMarkdownEditor != true {
            await Task.yield(); guard isCurrent() else { return false }
            onClaimResultsFocus(); return keyRouter.requestFocus()
        }
        let wait: (Int, @escaping @MainActor () -> Bool) async -> Bool = { req, check in
            var streak = 0, ok = false
            await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
                guard isCurrent() else { return .done }
                streak = check() ? streak + 1 : 0; if streak >= req { ok = true; return .done }
                return .retry
            }
            return ok
        }
        guard await wait(1, { tracker.window?.isMarkdownEditorFirstResponder == true }) else { return false }
        await Task.yield()
        guard isCurrent(), tracker.window?.isMarkdownEditorFirstResponder == true else { return false }
        onClaimResultsFocus(); guard keyRouter.requestFocus() else { return false }
        return await wait(2) { keyRouter.isFirstResponder }
    }
}

@MainActor
final class WorkspaceSearchFocusAttemptController {
    enum AttemptKind: Equatable { case requestedFocus, forcedHandoff }
    private var task: Task<Void, Never>?, kind: AttemptKind?, token: UInt64?, activeInst: UInt64?, seq: UInt64 = 0

    @discardableResult
    func replace(
        kind: AttemptKind? = nil, token: UInt64? = nil, operation: @escaping @MainActor () async -> Void
    ) -> Bool {
        if kind != nil, self.kind == kind, self.token == token, task != nil { return false }
        task?.cancel(); self.kind = kind; self.token = token; seq &+= 1; let inst = seq; activeInst = inst
        task = Task { @MainActor in
            await operation()
            if activeInst == inst { task = nil; self.kind = nil; self.token = nil; activeInst = nil }
        }
        return true
    }

    func cancel(kind expected: AttemptKind? = nil) {
        if let expected, kind != expected { return }
        task?.cancel(); task = nil; kind = nil; token = nil; activeInst = nil
    }

    deinit { task?.cancel() }
}
