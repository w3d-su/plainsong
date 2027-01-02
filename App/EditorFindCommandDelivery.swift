import AppKit
import EditorKit
import Foundation
import MarkdownCore

/// Whether a selection the editor has applied may be interpreted against App's current text.
///
/// A native selection is an offset into whatever source the editor currently holds. During a
/// document switch, or a same-URL Reload, that is still the *previous* content while App has
/// already moved on — so a range copied out of it would index new text with old offsets.
/// Identity, installed state, revision, and bounds must all agree.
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

/// First-responder eligibility for the in-document find menu commands (⌘F / ⌘G / ⇧⌘G / ⌘E).
enum EditorFindResponderSupport {
    /// `override` is `EditorFindHost.keyWindowOverride`: when installed it is authoritative,
    /// even when it designates no window, so a test host's real key window cannot leak in.
    @MainActor
    static func keyWindowHasEditorOrFindField(override: (() -> NSWindow?)? = nil) -> Bool {
        let keyWindow = override != nil ? override?() : NSApp.keyWindow
        guard let window = keyWindow else { return false }
        return windowHasEditorOrFindChrome(window)
    }

    /// Whether `window`'s first responder is the editor or an owned find field (the query or
    /// the replacement field; both count as provenance for that window, §5.1).
    ///
    /// This covers only what AppKit can actually answer. The bar's other controls (Aa,
    /// whole-word, Next, Previous, Done) are plain SwiftUI: macOS flattens them and the
    /// editor into a single hosting view, so there is no find-bar-specific ancestor to walk
    /// and no reliable per-control `NSView` to identify. Focus on those is reported by
    /// SwiftUI instead — see `AppState.isEditorFindCommandContextActive()`, which consults
    /// `chromeFocusByWindow` first and falls back to this check whenever that path does not
    /// apply: the bar is hidden, **or** the key window has no entry of its own.
    ///
    /// Every check is scoped to `window`. It previously asked
    /// `EditorSelectionProbe.keyWindowHasEditorFocus()` first, which answers about
    /// `NSApp.keyWindow` — so asking about window B returned `true` whenever window A held
    /// editor focus. Exposed for tests, which rely on that scoping.
    @MainActor
    static func windowHasEditorOrFindChrome(_ window: NSWindow) -> Bool {
        if EditorSelectionProbe.hasEditorFocus(in: window) { return true }
        guard let first = window.firstResponder else { return false }
        return matchesEditorOrFindFieldResponder(first)
    }

    /// The owned find-bar view with `identifier` under `root` (fields, row buttons).
    @MainActor
    static func ownedView(_ identifier: String, under root: NSView) -> NSView? {
        if root.accessibilityIdentifier() == identifier { return root }
        // Not `lazy.compactMap(…).first`: that searches the matching subview twice at every level.
        for view in root.subviews {
            if let match = ownedView(identifier, under: view) { return match }
        }
        return nil
    }

    @MainActor
    private static func matchesEditorOrFindFieldResponder(_ first: NSResponder) -> Bool {
        if let view = first as? NSView, matchesEditorOrFindField(view) { return true }
        guard let textView = first as? NSTextView else { return false }
        if textView.enclosingScrollView?.documentView?.accessibilityIdentifier()
            == EditorAccessibility.textViewIdentifier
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
        // Field editor owned by an owned find NSTextField.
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

    /// The owned AppKit find chrome: both fields, the disclosure, and the replacement row's
    /// buttons (`EditorFindBarButton`), which Full Keyboard Access focuses as real responders.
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

/// Delivers in-document find commands via the AppKit responder chain (gate §6.3),
/// matching Format commands and the F0 `sendAction` proof path.
///
/// The selectors and the concrete editor type live behind `EditorFindCommandDispatcher` in
/// EditorKit (project-reference.md §6.1); App only consumes the delivered/not-delivered result.
///
/// Falls back to the key window's façade whenever the editor is not on the responder path
/// but the command is still eligible — the owned query field or its field editor holds
/// focus, **or** SwiftUI focus sits on the bar's own chrome. A hook invoked from a text
/// view passes that view's window, so the command cannot land on a different façade.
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

    /// Edit ▸ Find and Replace…. Uses ⌘F's eligibility and the existing query-focus receipt;
    /// there is no EditorKit selector because the App intent decides everything it needs.
    @discardableResult
    static func performShowFindAndReplace() -> Bool {
        guard let appState = menuFacade(), appState.hasOpenDocument, appState.isEditorFindCommandContextActive() else {
            return false
        }
        appState.showOrRefocusEditorFindAndReplace()
        return true
    }

    /// Edit ▸ Replace. Eligible only from the key window's editor or owned field editors with
    /// the bar visible and the row expanded; delivery reaches only that window's editor.
    @discardableResult
    static func performReplace() -> Bool {
        menuFacade()?.performEditorReplaceMenuCommand() != nil
    }

    /// Edit ▸ Replace All, with the same eligibility as Replace.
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

    /// The text view's window wins. Menu fallbacks, which have no originating editor, use the
    /// key façade and do not fall back to a main window.
    private static func facade(for window: NSWindow?) -> AppState? {
        if let window, let facade = KeyWindowRouter.shared.facade(for: window) { return facade }
        return menuFacade()
    }

    private static func menuFacade() -> AppState? {
        KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
    }
}
