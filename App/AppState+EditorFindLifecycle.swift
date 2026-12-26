import AppKit
import EditorKit
import Foundation
import MarkdownCore

@MainActor
extension AppState {
    // MARK: - Lifecycle

    func notifyEditorFindDocumentDidChange() {
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        cancelPublishedFindNavigationOnSharedChannel()
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity, text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
        if editorFindHost.controller.documentBinding.identity != binding.identity {
            editorFindHost.controller.rebindDocument(binding)
        } else {
            editorFindHost.controller.documentTextDidChange(text: binding.text, revision: binding.revision)
        }
    }

    func notifyEditorFindExternalContentDidReplace() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        notifyEditorFindDocumentDidChange()
    }

    func notifyEditorFindExternalContentDidReplace(inWindowsShowing session: DocumentSession) {
        for facade in allFacadesIncludingSelf() where facade.shownSession === session {
            facade.notifyEditorFindExternalContentDidReplace()
        }
    }

    func notifyEditorFindDocumentIdentityDidRekey() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.latestKnownEditorSelection = nil
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        editorFindHost.controller.rebindDocument(EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity, text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        ))
    }

    func notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing session: DocumentSession) {
        for facade in allFacadesIncludingSelf() where facade.shownSession === session {
            facade.notifyEditorFindDocumentIdentityDidRekey()
        }
    }

    func notifyEditorFindWorkspaceSearchWillNavigate(to selection: NSRange) {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        editorFindHost.latestKnownEditorSelection = nil
        guard editorFindHost.ui.isBarVisible || editorFindHost.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled()
        syncEditorFindControllerDocument()
        yieldEditorFindNavigation(caretAnchorUTF16: selection.location)
    }

    func yieldEditorFindNavigation(caretAnchorUTF16 anchor: Int?) {
        guard let query = editorFindHost.controller.query, !query.pattern.isEmpty else {
            editorFindHost.controller.cancelInFlightWork()
            cancelPublishedFindNavigationOnSharedChannel()
            return
        }
        if let anchor { editorFindHost.controller.setCaretAnchor(anchor) }
        editorFindHost.controller.setQuery(query, emitsNavigation: false)
    }

    func notifyEditorFindDocumentDidSwitch() {
        advanceEditorReplaceAuthorityGeneration()
        clearEditorReplaceStatus()
        editorFindHost.latestKnownEditorSelection = nil
        cancelPublishedFindNavigationOnSharedChannel()
        guard hasOpenDocument else {
            editorFindHost.controller.clearForNoDocument()
            var ui = editorFindHost.ui
            ui.closeBar(); ui.isReplaceExpanded = false; ui.applySessionPresentation(nil)
            setEditorFindUI(ui)
            clearEditorFindChromeFocus()
            return
        }
        ensureEditorFindSessionObserverInstalled()
        let binding = EditorFindDocumentBinding(
            identity: activeEditorDocumentIdentity, text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
        if editorFindHost.ui.isBarVisible {
            var ui = editorFindHost.ui
            ui.resetChromeKeepingQuery()
            setEditorFindUI(ui)
            editorFindHost.controller.rebindDocument(binding)
        } else if editorFindHost.controller.query != nil {
            editorFindHost.controller.rebindDocument(binding)
        }
    }

    func notifyEditorFindWorkspaceDidClose() {
        advanceEditorReplaceAuthorityGeneration()
        cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.controller.clearForNoDocument()
        editorFindHost.latestKnownEditorSelection = nil
        var ui = editorFindHost.ui
        ui.closeBar(); ui.queryText = ""; ui.isReplaceExpanded = false
        ui.replacementText = ""; ui.replacementValidity = .valid; ui.applySessionPresentation(nil)
        setEditorFindUI(ui)
        setEditorReplaceReplacement("")
        clearEditorReplaceStatus()
        clearEditorFindChromeFocus()
    }

    // MARK: - Selection & Chrome Focus

    func refreshEditorFindCaretFromResponderIfPossible() {
        if let range = appliedEditorSelectionUTF16() {
            editorFindHost.controller.setCaretAnchor(range.location)
        } else if let known = usableCachedEditorSelection() {
            editorFindHost.controller.setCaretAnchor(known.location)
        }
    }

    func usableCachedEditorSelection() -> NSRange? {
        guard let known = editorFindHost.latestKnownEditorSelection,
              known.documentIdentity == activeEditorDocumentIdentity,
              known.sourceRevision == shownSession.version,
              NSMaxRange(known.range) <= (shownSession.text as NSString).length
        else { return nil }
        return known.range
    }

    func appliedEditorSelectionUTF16() -> NSRange? {
        guard let applied = EditorSelectionProbe.keyWindowAppliedEditorSelection(),
              EditorFindAppliedSelectionPolicy.accepts(
                  applied, identity: activeEditorDocumentIdentity,
                  revision: shownSession.version, textUTF16Length: (shownSession.text as NSString).length
              )
        else { return nil }
        editorFindHost.latestKnownEditorSelection = EditorFindCachedSelection(
            documentIdentity: applied.documentIdentity, sourceRevision: shownSession.version, range: applied.range
        )
        return applied.range
    }

    func currentEditorSelectionUTF16() -> NSRange {
        appliedEditorSelectionUTF16() ?? usableCachedEditorSelection() ?? NSRange(location: 0, length: 0)
    }

    func hasKeyWindowFindChromeFocus() -> Bool {
        let keyWindowNumber = editorFindHost.keyWindowOverride?()?.windowNumber
            ??
            (editorFindHost
                .keyWindowOverride != nil ? nil :
                (editorFindHost.keyWindowNumberOverride ?? NSApp.keyWindow?.windowNumber))
        return keyWindowNumber.flatMap { editorFindHost.chromeFocusByWindow[$0] } != nil
    }

    func setEditorFindChromeFocus(_ focus: EditorFindChromeFocus?, inWindowNumber windowNumber: Int?) {
        guard let windowNumber, editorFindHost.chromeFocusByWindow[windowNumber] != focus else { return }
        editorFindHost.chromeFocusByWindow[windowNumber] = focus
        advanceEditorReplaceAuthorityGeneration()
        objectWillChange.send()
    }

    func clearEditorFindChromeFocus() {
        guard !editorFindHost.chromeFocusByWindow.isEmpty else { return }
        editorFindHost.chromeFocusByWindow.removeAll()
        advanceEditorReplaceAuthorityGeneration()
        objectWillChange.send()
    }

    func editorFindKeyWindow() -> NSWindow? {
        editorFindHost.keyWindowOverride != nil ? editorFindHost.keyWindowOverride?() : NSApp.keyWindow
    }

    func keyWindowFindFieldIsComposing() -> Bool {
        guard let keyWindow = editorFindKeyWindow() else { return false }
        return editorFindHost.replaceMarkedTextOwners.hasMarkedText(in: ObjectIdentifier(keyWindow))
    }

    func handOffEditorReplaceFocus(fromRemoved identifier: String, in window: NSWindow) {
        let ui = editorFindHost.ui
        guard ui.isBarVisible, let root = window.contentView else { return }
        var targets: [String] = []
        if ui.isReplaceExpanded, identifier == EditorFindAccessibility.replaceCancelButton {
            if editorReplaceHasQuery, ui.replacementValidity == .valid {
                targets.append(EditorFindAccessibility.replaceAllButton)
            }
            targets.append(EditorFindAccessibility.replacementField)
        }
        targets.append(EditorFindAccessibility.queryField)
        for target in targets where target != identifier {
            if let view = EditorFindResponderSupport.ownedView(target, under: root),
               window.makeFirstResponder(view)
            { return }
        }
    }

    func scheduleStaleEditorReplaceBlockedStatusCheck() {
        guard editorFindHost.replaceStatus?.blockedReason != nil,
              !editorFindHost.isBlockedStatusCheckPending else { return }
        editorFindHost.isBlockedStatusCheckPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            editorFindHost.isBlockedStatusCheckPending = false
            guard let reason = editorFindHost.replaceStatus?.blockedReason,
                  editorReplaceAuthorizationDecision(for: shownSession) != .refused(reason)
            else { return }
            clearEditorReplaceStatus()
        }
    }

    private func allFacadesIncludingSelf() -> [AppState] {
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) { facades.insert(self, at: 0) }
        return facades
    }
}
