import AppKit
import EditorKit
import Foundation
import MarkdownCore

@MainActor
extension AppState {
    enum EditorFindStepDirection { case next, previous }
    var editorFindMatchHighlight: EditorFindMatchHighlightRequest? {
        editorFindHost.ui.isBarVisible ? editorFindHost.matchHighlightRequest : nil
    }

    private var findBinding: EditorFindDocumentBinding {
        .init(
            identity: activeEditorDocumentIdentity,
            text: shownSession.text,
            revision: UInt64(max(0, shownSession.version))
        )
    }

    private func makeQuery() -> TextSearchQuery {
        let ui = editorFindHost.ui
        return .init(
            pattern: ui.queryText,
            caseSensitivity: ui.matchCase ? .sensitive : .smart,
            wholeWord: ui.wholeWord
        )
    }

    @discardableResult
    func setEditorFindUI(_ ui: EditorFindUIState) -> Bool {
        let host = editorFindHost, old = host.ui
        guard !ui.isLiterallyIdentical(to: old) else { return false }
        if old.queryText != ui.queryText || old.matchCase != ui.matchCase || old.wholeWord != ui.wholeWord,
           host.replaceBatch.isPreparing { host.replaceBatch.supersede() }
        if old.isReplaceRowActive, !ui.isReplaceRowActive { clearEditorReplaceStatus() }
        if old.isBarVisible != ui.isBarVisible || old.isReplaceExpanded != ui.isReplaceExpanded
            || old.focusRequestID != ui.focusRequestID || old.focusAppliedID != ui.focusAppliedID
            || old.focusSupersededID != ui.focusSupersededID { advanceEditorReplaceAuthorityGeneration() }
        host.ui = ui; objectWillChange.send(); return true
    }

    @discardableResult
    func mutateEditorFindUI(_ update: (inout EditorFindUIState) -> Void) -> Bool {
        var ui = editorFindHost.ui; update(&ui); return setEditorFindUI(ui)
    }

    func ensureEditorFindSessionObserverInstalled() {
        let host = editorFindHost, ctrl = host.controller; guard !host.didInstallSessionObserver else { return }
        host.didInstallSessionObserver = true; installEditorReplacePresentationIfNeeded()
        ctrl.navigationIDProvider = { [weak self] in self?.advanceEditorNavigationGeneration() ?? 0 }
        ctrl.onSessionDidChange = { [weak self] in
            guard let self else { return }
            publishEditorFindSessionPresentation()
            if ctrl.session == nil, ctrl.pendingNavigationCommand == nil {
                cancelPublishedFindNavigationOnSharedChannel()
            } else if let cmd = ctrl.pendingNavigationCommand,
                      host.lastPublishedFindNavigationID.map({ cmd.id > $0 }) ?? true
            {
                host.lastPublishedFindNavigationID = cmd.id
                publishEditorNavigationCommand(nil); publishEditorNavigationCommand(cmd)
            }
        }
    }

    func isEditorFindCommandContextActive() -> Bool {
        guard hasOpenDocument else { return false }
        let host = editorFindHost
        if let override = host.commandContextOverride { return override }
        let num = host.keyWindowOverride.map { $0()?.windowNumber } ?? host.keyWindowNumberOverride ?? NSApp.keyWindow?
            .windowNumber
        if host.ui.isBarVisible, num.flatMap({ host.chromeFocusByWindow[$0] }) != nil { return true }
        return EditorFindResponderSupport.keyWindowHasEditorOrFindField(override: host.keyWindowOverride)
    }

    func showOrRefocusEditorFind() {
        guard hasOpenDocument, isEditorFindCommandContextActive() else { return }
        ensureEditorFindSessionObserverInstalled()
        if let rng = editorSelectionUTF16() { editorFindHost.controller.setCaretAnchor(rng.location) }
        let wasVisible = editorFindHost.ui.isBarVisible
        mutateEditorFindUI { $0.isBarVisible = true; $0.requestFocusAndSelectAll() }
        syncEditorFindControllerDocument()
        if !wasVisible, !editorFindHost.ui.queryText.isEmpty { pushEditorFindQueryToController() }
    }

    func closeEditorFindBar() {
        guard editorFindHost.ui.isBarVisible else { return }
        mutateEditorFindUI { $0.isBarVisible = false; $0.supersedePendingFocus() }
        clearEditorFindChromeFocus(); cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.controller.suspendNavigation(); requestEditorFocus()
    }

    @discardableResult
    func closeEditorFindBarFromEditorEscape() -> Bool {
        guard editorFindHost.ui.isBarVisible else { return false }
        closeEditorFindBar(); return true
    }

    func closeEditorFindBarFromExitCommand() {
        let busy = editorFindKeyWindow()
            .map { editorFindHost.replaceMarkedTextOwners.hasMarkedText(in: ObjectIdentifier($0)) } ?? false
        if editorFindHost.ui.isBarVisible, !busy { closeEditorFindBar() }
    }

    func supersedePendingEditorFindFocus() {
        mutateEditorFindUI { $0.supersedePendingFocus() }
    }

    func markEditorFindFocusApplied(_ requestID: UInt64) {
        let ui = editorFindHost.ui
        if requestID == ui.focusRequestID, EditorFindFocusArbitration.shouldApplyFocus(
            requestID: requestID, appliedID: ui.focusAppliedID, supersededID: ui.focusSupersededID, isKeyWindow: true
        ) { mutateEditorFindUI { $0.focusAppliedID = requestID } }
    }

    func markEditorFindSelectAllApplied(_ requestID: UInt64) {
        let ui = editorFindHost.ui
        if requestID == ui.selectAllRequestID, requestID > 0, requestID > ui.selectAllAppliedID {
            mutateEditorFindUI { $0.selectAllAppliedID = requestID }
        }
    }

    func editorFindNext() {
        if isEditorFindCommandContextActive() { stepEditorFindFromBarControl(.next) }
    }

    func editorFindPrevious() {
        if isEditorFindCommandContextActive() { stepEditorFindFromBarControl(.previous) }
    }

    func stepEditorFindFromBarControl(_ direction: EditorFindStepDirection) {
        guard hasOpenDocument else { return }
        ensureEditorFindSessionObserverInstalled()
        if let rng = editorSelectionUTF16() { editorFindHost.controller.setCaretAnchor(rng.location) }
        if !editorFindHost.ui.isBarVisible { syncEditorFindControllerDocument() }
        if direction == .next { editorFindHost.controller.findNext() } else { editorFindHost.controller.findPrevious() }
    }

    func useSelectionForEditorFind() {
        guard hasOpenDocument, isEditorFindCommandContextActive() else { return }
        ensureEditorFindSessionObserverInstalled()
        let sel = editorSelectionUTF16() ?? NSRange(location: 0, length: 0), text = shownSession.text as NSString
        editorFindHost.controller.setCaretAnchor(sel.location)
        guard sel.location != NSNotFound, sel.length > 0, NSMaxRange(sel) <= text.length else { return }
        let selected = text.substring(with: sel)
        guard !selected.isEmpty, selected.utf16.count <= TextSearchEngine.maximumPatternUTF16Length,
              !selected.contains(where: \.isNewline) else { return }
        mutateEditorFindUI { $0.queryText = selected }
        syncEditorFindControllerDocument(); cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.controller.setQuery(makeQuery(), emitsNavigation: false)
    }

    func handleEditorFindQueryTextChange(_ text: String) {
        ensureEditorFindSessionObserverInstalled(); mutateEditorFindUI { $0.queryText = text }
        syncEditorFindControllerDocument()
        if let known = editorSelectionUTF16(probeLive: false) {
            editorFindHost.controller.setCaretAnchor(known.location)
        }
        cancelPublishedFindNavigationOnSharedChannel(); pushEditorFindQueryToController()
    }

    func setEditorFindMatchCase(_ matchCase: Bool) {
        updateEditorFindOption(\.matchCase, to: matchCase)
    }

    func updateEditorFindOption(_ keyPath: WritableKeyPath<EditorFindUIState, Bool>, to value: Bool) {
        guard editorFindHost.ui[keyPath: keyPath] != value else { return }
        mutateEditorFindUI { $0[keyPath: keyPath] = value }
        ensureEditorFindSessionObserverInstalled(); syncEditorFindControllerDocument()
        cancelPublishedFindNavigationOnSharedChannel(); pushEditorFindQueryToController()
    }

    func syncEditorFindControllerDocument() {
        let ctrl = editorFindHost.controller; guard hasOpenDocument else { ctrl.clearForNoDocument(); return }
        let binding = findBinding, cur = ctrl.documentBinding
        if cur.identity != binding.identity || cur.identity == nil {
            ctrl.rebindDocument(binding)
        } else if cur.revision != binding.revision || !ExactSourceText.matches(cur.text, binding.text) {
            ctrl.documentTextDidChange(text: binding.text, revision: binding.revision)
        }
    }

    func pushEditorFindQueryToController() {
        ensureEditorFindSessionObserverInstalled()
        if editorFindHost.ui.queryText.isEmpty {
            editorFindHost.controller.setQuery(nil); publishEditorFindSessionPresentation()
        } else { editorFindHost.controller.setQuery(makeQuery()) }
    }

    private func publishEditorFindSessionPresentation() {
        let host = editorFindHost, prev = host.matchHighlightRequest
        host.matchHighlightRequest = host.controller.session.flatMap { sess in
            guard !sess.query.pattern.isEmpty, !sess.matches.isEmpty else { return nil }
            return .init(
                generation: host.controller.queryGeneration, matches: sess.matches.map(\.range),
                currentIndex: sess.currentOrdinal.map { $0 - 1 }
            )
        }
        if !mutateEditorFindUI({ $0.applySessionPresentation(host.controller.session) }),
           host.matchHighlightRequest != prev { objectWillChange.send() }
    }

    func cancelPublishedFindNavigationOnSharedChannel(file: StaticString = #fileID, line: UInt = #line) {
        let id = advanceEditorNavigationGeneration(); editorFindHost.lastPublishedFindNavigationID = id
        publishEditorNavigationCommand(.cancel(id: id), file: file, line: line)
    }

    func notifyEditorFindDocumentDidChange() {
        let host = editorFindHost, ctrl = host.controller
        guard host.ui.isBarVisible || ctrl.query != nil else { return }
        ensureEditorFindSessionObserverInstalled(); cancelPublishedFindNavigationOnSharedChannel()
        let binding = findBinding
        if ctrl.documentBinding.identity != binding.identity { ctrl.rebindDocument(binding) } else {
            ctrl.documentTextDidChange(text: binding.text, revision: binding.revision)
        }
    }

    func notifyEditorFindExternalContentDidReplace() {
        advanceEditorReplaceAuthorityGeneration(); clearEditorReplaceStatus(); notifyEditorFindDocumentDidChange()
    }

    func notifyEditorFindExternalContentDidReplace(inWindowsShowing session: DocumentSession) {
        for facade in facadesShowing(session) {
            facade.notifyEditorFindExternalContentDidReplace()
        }
    }

    func notifyEditorFindDocumentIdentityDidRekey() {
        let host = editorFindHost
        advanceEditorReplaceAuthorityGeneration(); clearEditorReplaceStatus()
        cancelPublishedFindNavigationOnSharedChannel(); host.latestKnownEditorSelection = nil
        guard host.ui.isBarVisible || host.controller.query != nil else { return }
        ensureEditorFindSessionObserverInstalled(); host.controller.rebindDocument(findBinding)
    }

    func notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing session: DocumentSession) {
        for facade in facadesShowing(session) {
            facade.notifyEditorFindDocumentIdentityDidRekey()
        }
    }

    func notifyEditorFindWorkspaceSearchWillNavigate(to selection: NSRange) {
        let host = editorFindHost, ctrl = host.controller
        advanceEditorReplaceAuthorityGeneration(); clearEditorReplaceStatus(); host.latestKnownEditorSelection = nil
        guard host.ui.isBarVisible || ctrl.query != nil else { return }
        ensureEditorFindSessionObserverInstalled(); syncEditorFindControllerDocument()
        guard let query = ctrl.query, !query.pattern.isEmpty else {
            ctrl.cancelInFlightWork(); cancelPublishedFindNavigationOnSharedChannel(); return
        }
        ctrl.setCaretAnchor(selection.location); ctrl.setQuery(query, emitsNavigation: false)
    }

    func notifyEditorFindDocumentDidSwitch() {
        let host = editorFindHost, ctrl = host.controller
        advanceEditorReplaceAuthorityGeneration(); clearEditorReplaceStatus()
        host.latestKnownEditorSelection = nil; cancelPublishedFindNavigationOnSharedChannel()
        guard hasOpenDocument else {
            ctrl.clearForNoDocument()
            mutateEditorFindUI {
                $0.isBarVisible = false; $0.supersedePendingFocus()
                $0.isReplaceExpanded = false; $0.applySessionPresentation(nil)
            }
            clearEditorFindChromeFocus(); return
        }
        ensureEditorFindSessionObserverInstalled()
        if host.ui.isBarVisible {
            mutateEditorFindUI { $0.matchCounterText = ""; $0.isTruncated = false }; ctrl.rebindDocument(findBinding)
        } else if ctrl.query != nil { ctrl.rebindDocument(findBinding) }
    }

    func notifyEditorFindWorkspaceDidClose() {
        advanceEditorReplaceAuthorityGeneration(); cancelPublishedFindNavigationOnSharedChannel()
        editorFindHost.controller.clearForNoDocument(); editorFindHost.latestKnownEditorSelection = nil
        mutateEditorFindUI {
            $0.isBarVisible = false; $0.supersedePendingFocus(); $0.queryText = ""; $0.isReplaceExpanded = false
            $0.replacementText = ""; $0.replacementValidity = .valid; $0.applySessionPresentation(nil)
        }
        setEditorReplaceReplacement(""); clearEditorReplaceStatus(); clearEditorFindChromeFocus()
    }

    private func editorSelectionUTF16(probeLive: Bool = true) -> NSRange? {
        let len = (shownSession.text as NSString).length
        if probeLive, let applied = EditorSelectionProbe.keyWindowAppliedEditorSelection(),
           EditorFindAppliedSelectionPolicy.accepts(
               applied, identity: activeEditorDocumentIdentity, revision: shownSession.version, textUTF16Length: len
           )
        {
            editorFindHost.latestKnownEditorSelection = .init(
                documentIdentity: applied.documentIdentity, sourceRevision: shownSession.version, range: applied.range
            )
            return applied.range
        }
        guard let known = editorFindHost.latestKnownEditorSelection,
              known.documentIdentity == activeEditorDocumentIdentity,
              known.sourceRevision == shownSession.version, NSMaxRange(known.range) <= len else { return nil }
        return known.range
    }

    func setEditorFindChromeFocus(_ focus: EditorFindChromeFocus?, inWindowNumber windowNumber: Int?) {
        guard let windowNumber, editorFindHost.chromeFocusByWindow[windowNumber] != focus else { return }
        editorFindHost.chromeFocusByWindow[windowNumber] = focus
        advanceEditorReplaceAuthorityGeneration(); objectWillChange.send()
    }

    func clearEditorFindChromeFocus() {
        guard !editorFindHost.chromeFocusByWindow.isEmpty else { return }
        editorFindHost.chromeFocusByWindow.removeAll(); advanceEditorReplaceAuthorityGeneration(); objectWillChange
            .send()
    }

    func editorFindKeyWindow() -> NSWindow? {
        editorFindHost.keyWindowOverride != nil ? editorFindHost.keyWindowOverride?() : NSApp.keyWindow
    }

    func trackReplaceMarkedTextOwner(_ field: NSTextField, mounted: Bool) {
        let owners = editorFindHost.replaceMarkedTextOwners
        if mounted { owners.register(field) } else { owners.unregister(field) }
        advanceEditorReplaceAuthorityGeneration()
    }

    func handOffEditorReplaceFocus(fromRemoved identifier: String, in window: NSWindow) {
        let ui = editorFindHost.ui, acc = EditorFindAccessibility.self
        guard ui.isBarVisible, let root = window.contentView else { return }
        var targets: [String] = []
        if ui.isReplaceExpanded, identifier == acc.replaceCancelButton {
            if editorFindHost.controller.query.map({ !$0.pattern.isEmpty }) == true, ui.replacementValidity == .valid {
                targets.append(acc.replaceAllButton)
            }
            targets.append(acc.replacementField)
        }
        targets.append(acc.queryField)
        for target in targets where target != identifier {
            if let view = root.firstSubview(matching: { $0.accessibilityIdentifier() == target }),
               window.makeFirstResponder(view) { return }
        }
    }

    func scheduleStaleEditorReplaceBlockedStatusCheck() {
        guard editorFindHost.replaceStatus?.blockedReason != nil,
              !editorFindHost.isBlockedStatusCheckPending else { return }
        editorFindHost.isBlockedStatusCheckPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            editorFindHost.isBlockedStatusCheckPending = false
            if let reason = editorFindHost.replaceStatus?.blockedReason,
               editorReplaceAuthorizationDecision(for: shownSession) != .refused(reason) { clearEditorReplaceStatus() }
        }
    }

    private func facadesShowing(_ session: DocumentSession) -> [AppState] {
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) { facades.insert(self, at: 0) }
        return facades.filter { $0.shownSession === session }
    }
}
