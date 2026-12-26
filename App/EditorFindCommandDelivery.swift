import AppKit
import EditorKit
import Foundation
import MarkdownCore

enum EditorFindAppliedSelectionPolicy {
    static func accepts(
        _ applied: EditorAppliedSelection, identity: EditorDocumentIdentity?,
        revision: Int, textUTF16Length: Int
    ) -> Bool {
        applied.isDocumentInstalled
            && applied.documentIdentity != nil
            && applied.documentIdentity == identity
            && applied.sourceRevision == revision
            && applied.range.fits(inUTF16Length: textUTF16Length)
    }
}

enum EditorFindResponderSupport {
    @MainActor
    static func keyWindowHasEditorOrFindField(override: (() -> NSWindow?)? = nil) -> Bool {
        let keyWindow = override != nil ? override?() : NSApp.keyWindow
        guard let window = keyWindow else { return false }
        return windowHasEditorOrFindChrome(window)
    }

    @MainActor
    static func windowHasEditorOrFindChrome(_ window: NSWindow) -> Bool {
        if EditorSelectionProbe.hasEditorFocus(in: window) { return true }
        guard let first = window.firstResponder else { return false }
        return matchesEditorOrFindFieldResponder(first)
    }

    @MainActor
    static func ownedView(_ identifier: String, under root: NSView) -> NSView? {
        if root.accessibilityIdentifier() == identifier { return root }
        return root.subviews.lazy.compactMap { ownedView(identifier, under: $0) }.first
    }

    @MainActor
    private static func matchesEditorOrFindFieldResponder(_ first: NSResponder) -> Bool {
        if let view = first as? NSView, matchesEditorOrFindField(view) { return true }
        guard let textView = first as? NSTextView else { return false }
        if textView.enclosingScrollView?.documentView?.accessibilityIdentifier() == EditorAccessibility
            .textViewIdentifier
        {
            return true
        }
        if let doc = textView.enclosingScrollView?.documentView as? NSView, matchesEditorOrFindField(doc) {
            return true
        }
        var view = textView.superview
        while let current = view {
            if matchesEditorOrFindField(current) { return true }
            view = current.superview
        }
        if let field = textView.delegate as? NSTextField,
           isOwnedFindFieldIdentifier(field.accessibilityIdentifier())
        {
            return true
        }
        return false
    }

    @MainActor
    private static func matchesEditorOrFindField(_ view: NSView) -> Bool {
        let identifier = view.accessibilityIdentifier()
        if identifier == EditorAccessibility.textViewIdentifier || isOwnedFindFieldIdentifier(identifier) {
            return true
        }
        return (view as? NSTextField).map { isOwnedFindFieldIdentifier($0.accessibilityIdentifier()) } ?? false
    }

    private static func isOwnedFindFieldIdentifier(_ identifier: String?) -> Bool {
        switch identifier {
        case EditorFindAccessibility.queryField, EditorFindAccessibility.replacementField,
             EditorFindAccessibility.replaceDisclosure, EditorFindAccessibility.replaceButton,
             EditorFindAccessibility.replaceAllButton, EditorFindAccessibility.replaceCancelButton:
            true
        default: false
        }
    }
}

@MainActor
enum EditorFindCommandDelivery {
    static func installHooks() {
        EditorFindActionHooks.showFind = { facade(for: $0)?.showOrRefocusEditorFind() }
        EditorFindActionHooks.findNext = { facade(for: $0)?.editorFindNext() }
        EditorFindActionHooks.findPrevious = { facade(for: $0)?.editorFindPrevious() }
        EditorFindActionHooks.useSelectionForFind = { facade(for: $0)?.useSelectionForEditorFind() }
        EditorFindActionHooks.cancelFind = { facade(for: $0)?.closeEditorFindBarFromEditorEscape() ?? false }
    }

    @discardableResult
    static func performShowFind() -> Bool {
        perform(.show) { $0.showOrRefocusEditorFind() }
    }

    @discardableResult
    static func performFindNext() -> Bool {
        perform(.next) { $0.editorFindNext() }
    }

    @discardableResult
    static func performFindPrevious() -> Bool {
        perform(.previous) { $0.editorFindPrevious() }
    }

    @discardableResult
    static func performUseSelectionForFind() -> Bool {
        perform(.useSelection) { $0.useSelectionForEditorFind() }
    }

    @discardableResult
    static func performShowFindAndReplace() -> Bool {
        guard let appState = menuFacade(), appState.hasOpenDocument, appState.isEditorFindCommandContextActive() else {
            return false
        }
        appState.showOrRefocusEditorFindAndReplace()
        return true
    }

    @discardableResult
    static func performReplace() -> Bool {
        menuFacade()?.performEditorReplaceMenuCommand() != nil
    }

    @discardableResult
    static func performReplaceAll() -> Bool {
        menuFacade()?.performEditorReplaceAllMenuCommand() ?? false
    }

    private static func perform(_ command: EditorFindCommand, fallback: (AppState) -> Void) -> Bool {
        if EditorFindCommandDispatcher.send(command) { return true }
        guard let appState = menuFacade(), appState.isEditorFindCommandContextActive() else { return false }
        fallback(appState)
        return true
    }

    private static func facade(for window: NSWindow?) -> AppState? {
        if let window, let facade = KeyWindowRouter.shared.facade(for: window) { return facade }
        return menuFacade()
    }

    private static func menuFacade() -> AppState? {
        KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
    }
}
