import AppKit
import Foundation

/// App-global key-window map (`docs/window-state-gates.md` §5.1). One façade per workspace
/// window shares the process registry; menus and the ⇧⌘F hot key read the key façade here
/// and do not fall back to a main window while a non-workspace window is key.
@MainActor
final class KeyWindowRouter: ObservableObject {
    static let shared = KeyWindowRouter()

    #if DEBUG
        /// Test pin. Production never sets it. Checked before the live key window so fixtures
        /// that have not mounted an `NSWindow` still address their façade.
        weak var testingPin: AppState?
        /// When true, `testingKeyWindow` replaces `NSApp.keyWindow` (including `nil`).
        var testingUsesKeyWindowOverride = false
        weak var testingKeyWindow: NSWindow?
        /// Replaces `NSApp.isActive` in `focus` when set. A CI runner activates the hosted app
        /// and a local run does not, so tests of either focus path pin it.
        var testingAppIsActive: Bool?
    #endif

    private struct FacadeBox {
        weak var facade: AppState?
    }

    /// The scene that currently shows the owner. `token` fences a scene whose
    /// reopen wait expired: its later window must not attach as this claim.
    private struct OwnerClaim {
        weak var facade: AppState?
        let token: UUID
    }

    private struct WindowBox {
        weak var window: NSWindow?
    }

    private var facades: [ObjectIdentifier: FacadeBox] = [:]
    /// Insertion order. The first façade of a registry is its home window.
    private var facadeOrder: [ObjectIdentifier] = []
    private var windowsByFacade: [ObjectIdentifier: WindowBox] = [:]
    private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var noticeOwners: [UUID: FacadeBox] = [:]
    /// App-owned façades a scene currently shows. Released when that scene's window closes,
    /// or when a reopen wait expires before the window attaches, so the next scene (Dock
    /// reopen, Finder open, or a retry) gets the owner back.
    private var claimedOwners: [ObjectIdentifier: OwnerClaim] = [:]
    /// Façades whose close `windowShouldClose` approved and whose `willClose` has not run.
    private var closingFacades: Set<ObjectIdentifier> = []
    private var resignObserver: NSObjectProtocol?
    private var becomeObserver: NSObjectProtocol?
    /// Last window a user-initiated refusal asked AppKit to focus. Weak, so a closed window
    /// does not stay alive here and stay in the registry's connected windows.
    private(set) weak var focusedWindowState: WindowState?

    private init() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated {
                KeyWindowRouter.shared.noteKeyChange(resigned: window)
            }
        }
        becomeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                KeyWindowRouter.shared.objectWillChange.send()
            }
        }
    }

    /// Native tabbing stays off until PR F. The app delegate calls this in
    /// `applicationWillFinishLaunching`, before any window exists.
    static func disableAutomaticWindowTabbing() {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    /// A scene has taken the owner, even if its window has not attached yet.
    func isOwnerClaimed(_ owner: AppState) -> Bool {
        claimedOwners[ObjectIdentifier(owner)]?.facade === owner
    }

    /// Gives a new scene the app-owned façade when no open scene shows it. Returns that
    /// scene's claim token, or nil while another scene shows the owner so the caller builds
    /// a sibling. Since D2 the owner keeps no document across a close, so its next scene is
    /// an empty window (`docs/decisions/2026-11-06-windows-d2-close-lifecycle.md`).
    func claimOwner(_ owner: AppState) -> UUID? {
        prune()
        let identifier = ObjectIdentifier(owner)
        guard claimedOwners[identifier]?.facade !== owner else { return nil }
        let token = UUID()
        claimedOwners[identifier] = OwnerClaim(facade: owner, token: token)
        WorkspaceSceneReopener.shared.remember(owner)
        track(owner)
        owner.reconnectReclaimedWindow()
        return token
    }

    /// Drops a claim whose window never attached. The scene that held the token keeps it;
    /// a later attach from that scene closes its window instead of sharing the owner.
    func releaseUnattachedClaim(_ owner: AppState) {
        prune()
        let identifier = ObjectIdentifier(owner)
        guard claimedOwners[identifier]?.facade === owner else { return }
        guard !hasAttachedWindow(owner) else { return }
        claimedOwners[identifier] = nil
    }

    func track(_ facade: AppState) {
        prune()
        let identifier = ObjectIdentifier(facade)
        if facades[identifier]?.facade !== facade {
            facadeOrder.removeAll { $0 == identifier }
            facadeOrder.append(identifier)
        }
        facades[identifier] = FacadeBox(facade: facade)
    }

    /// Idempotent: SwiftUI reports the hosting window on every view update.
    ///
    /// A scene that claimed the owner passes `ownerClaimToken`. A token that is no longer
    /// current belongs to a scene whose wait expired. That window is closed and does not
    /// replace the owner's window, close observer, claim, or prompts. Callers that pass nil
    /// attach directly; production workspace scenes pass the token from their holder.
    func attach(_ window: NSWindow, to facade: AppState, ownerClaimToken: UUID? = nil) {
        if let ownerClaimToken, !isCurrentOwnerClaim(ownerClaimToken, facade: facade) {
            closeRetiredOwnerScene(window)
            return
        }
        let identifier = ObjectIdentifier(facade)
        if isTracked(facade), windowsByFacade[identifier]?.window === window {
            if WindowOpenAdmission.admits(facade.windowState) {
                WorkspaceSceneReopener.shared.noteAttached(facade)
            }
            return
        }
        track(facade)
        window.tabbingMode = .disallowed
        // Until PR E decides restoration (WD5), only the app-owned window is restorable: a
        // relaunch must not bring other windows back as empty ones.
        window.isRestorable = claimedOwners[identifier]?.facade === facade
        if let existing = closeObservers[identifier] {
            NotificationCenter.default.removeObserver(existing)
        }
        windowsByFacade[identifier] = WindowBox(window: window)
        // §6.2: `windowShouldClose` asks the façade, which may refuse the close (WD8).
        WindowCloseInterceptor.install(on: window).closeDecision = { [weak facade] in
            facade?.approveWindowClose() ?? true
        }
        closeObservers[identifier] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak facade] _ in
            MainActor.assumeIsolated {
                guard let facade else { return }
                KeyWindowRouter.shared.closeFacade(facade)
            }
        }
        objectWillChange.send()
        // A refused scene owns no document, so a delegate veto must not keep its empty
        // window. `close` does not ask `windowShouldClose`; attach does not try again.
        guard WindowOpenAdmission.admits(facade.windowState) else {
            Task { @MainActor [weak window] in
                window?.close()
            }
            return
        }
        WorkspaceSceneReopener.shared.noteAttached(facade)
        // Hosted roots attach the owner without a token: they are its current scene.
        WorkspaceWindowRequests.shared.noteAttached(
            facade,
            ownerClaimToken: ownerClaimToken ?? claimedOwners[identifier]?.token
        )
    }

    func isHome(_ facade: AppState) -> Bool {
        home(for: facade.registry) === facade
    }

    /// The first admitting façade of `registry`. A refused scene is never home: it closes
    /// itself, and errors or the foreground autosave must not land there.
    func home(for registry: AppDocumentRegistry) -> AppState? {
        let peers = facades(in: registry)
        return peers.first { WindowOpenAdmission.admits($0.windowState) }
    }

    func hasAttachedWindow(_ facade: AppState) -> Bool {
        windowsByFacade[ObjectIdentifier(facade)]?.window != nil
    }

    func hasAttachedWindow(_ window: WindowState) -> Bool {
        guard let facade = facadesInOrder.first(where: { $0.windowState === window }) else { return false }
        return hasAttachedWindow(facade)
    }

    func peers(of facade: AppState) -> [AppState] {
        facades(in: facade.registry)
    }

    func facades(in registry: AppDocumentRegistry) -> [AppState] {
        facadesInOrder.filter { $0.registry === registry }
    }

    /// First live façade of any registry. Registry facts (recents) read it; commands never
    /// fall back to it.
    var firstLiveFacade: AppState? {
        facadesInOrder.first
    }

    /// The façade whose commands run. A key sheet or child window resolves to the workspace
    /// window it belongs to; any other key non-workspace window yields `nil`. With no key
    /// window the caller-supplied façade, or the only admitting façade, is the target.
    /// Several windows and no key window: no guess.
    func menuTarget(defaultFacade: AppState?) -> AppState? {
        prune()
        #if DEBUG
            if let testingPin { return testingPin }
        #endif
        if let key = routedKeyWindow() {
            return facade(for: key.sheetParent ?? key.parent ?? key)
        }
        if let defaultFacade { return defaultFacade }
        let admitting = facadesInOrder.filter { WindowOpenAdmission.admits($0.windowState) }
        return admitting.count == 1 ? admitting.first : nil
    }

    func facade(for window: NSWindow?) -> AppState? {
        guard let window else { return nil }
        return facadesInOrder.first { windowsByFacade[ObjectIdentifier($0)]?.window === window }
    }

    /// Finder/Dock/`onOpenURL` land on the frontmost admitting workspace window of this
    /// registry, never on a refused extra scene.
    func facadeForExternalOpen(fallback: AppState) -> AppState {
        let admitting = facades(in: fallback.registry).filter {
            WindowOpenAdmission.admits($0.windowState)
        }
        for window in NSApp.orderedWindows {
            if let facade = facade(for: window), admitting.contains(where: { $0 === facade }) {
                return facade
            }
        }
        if let home = home(for: fallback.registry), admitting.contains(where: { $0 === home }) {
            return home
        }
        return admitting.first ?? fallback
    }

    /// Brings `window` forward for a request the user made: a refused Quit, or WD1 focusing the
    /// window that already shows a file. Background failures such as autosave do not call this:
    /// making another window key would send the user's next keystroke into a different document.
    func focus(_ window: WindowState) {
        focusedWindowState = window
        guard let facade = facadesInOrder.first(where: { $0.windowState === window }),
              let host = windowsByFacade[ObjectIdentifier(facade)]?.window
        else {
            return
        }
        // Hosted tests and an inactive dev session must not steal the owner's key window. A
        // Finder or Dock open that arrives just before activation comes forward after it.
        guard isAppActive else {
            PendingWindowFocus.shared.request(host)
            return
        }
        PendingWindowFocus.shared.bringForward(host)
    }

    /// WD1 focus: only a window that is attached, not closing, and not presenting a sheet can
    /// come forward. Returns false, without focusing, otherwise (§4.1 option c fallback).
    func focusIfPossible(_ window: WindowState) -> Bool {
        guard let facade = facadesInOrder.first(where: { $0.windowState === window }),
              let host = windowsByFacade[ObjectIdentifier(facade)]?.window,
              host.attachedSheet == nil,
              !closingFacades.contains(ObjectIdentifier(facade))
        else {
            return false
        }
        focus(window)
        return true
    }

    /// A close that `windowShouldClose` approved. The window cannot be WD1's focus target from
    /// here until `closeFacade` runs.
    func noteCloseApproved(_ facade: AppState) {
        closingFacades.insert(ObjectIdentifier(facade))
        PendingWindowFocus.shared.cancel(ifTarget: windowsByFacade[ObjectIdentifier(facade)]?.window)
    }

    func isClosing(_ facade: AppState) -> Bool {
        closingFacades.contains(ObjectIdentifier(facade))
    }

    /// `skippingCloseChecks` closes a window this app just opened and left blank, without
    /// asking `windowShouldClose`.
    func closeAttachedWindow(of facade: AppState, skippingCloseChecks: Bool = false) {
        guard let window = windowsByFacade[ObjectIdentifier(facade)]?.window else { return }
        if skippingCloseChecks {
            window.close()
        } else {
            window.performClose(nil)
        }
    }

    func routeNotice(_ id: UUID, owner: AppState) {
        noticeOwners[id] = FacadeBox(facade: owner)
    }

    func forgetNotice(_ id: UUID) {
        noticeOwners[id] = nil
    }

    /// The façade that should show `id`, after its owner has closed.
    func noticeFacade(for id: UUID, registry: AppDocumentRegistry) -> AppState? {
        prune()
        if let owner = noticeOwners[id]?.facade, owner.registry === registry, isTracked(owner) {
            return owner
        }
        return home(for: registry)
    }

    /// Moves the home role, the foreground autosave, notices, and any error the closed façade
    /// was showing to a surviving admitting peer, then finishes the close (§6.2 steps 3–5):
    /// every window, the app-owned one included, leaves the registry inventories and keeps no
    /// document. The app-owned façade stays alive and admitted, and its next scene shows an
    /// empty window.
    func closeFacade(_ facade: AppState) {
        let identifier = ObjectIdentifier(facade)
        guard isTracked(facade) || windowsByFacade[identifier] != nil else { return }
        PendingWindowFocus.shared.cancel(ifTarget: windowsByFacade[identifier]?.window)
        if isHome(facade) {
            // The shared foreground timer captured this façade. Give its document the
            // per-session background task before the home role moves.
            facade.moveCurrentAutosaveToBackground(for: facade.shownSession)
        }
        if let observer = closeObservers.removeValue(forKey: identifier) {
            NotificationCenter.default.removeObserver(observer)
        }
        // Prompts are visible-window state. A closed window stays out of
        // isSaveBlockedByWindowPrompt; pending external text stays on the registry, and the
        // prompt comes back when a window shows that file again.
        facade.windowState.externalChangePrompt = nil
        facade.windowState.missingFilePrompt = nil
        facade.windowState.indeterminateFileWriteReconciliationPrompt = nil
        facade.finishWindowClose()
        // After the finish, so an error its LRU trim raised moves too.
        let next = peers(of: facade).first {
            $0 !== facade && WindowOpenAdmission.admits($0.windowState)
        }
        if let error = facade.presentedError, let next {
            next.presentedError = error
            facade.presentedError = nil
        }
        for (noticeID, owner) in noticeOwners where owner.facade === facade {
            noticeOwners[noticeID] = next.map { FacadeBox(facade: $0) }
        }
        let isOwner = claimedOwners.removeValue(forKey: identifier)?.facade === facade
        if !isOwner {
            WindowOpenAdmission.forget(facade.windowState)
        }
        facades[identifier] = nil
        windowsByFacade[identifier] = nil
        closingFacades.remove(identifier)
        facadeOrder.removeAll { $0 == identifier }
        objectWillChange.send()
    }

    #if DEBUG
        func resetFocusForTesting() {
            focusedWindowState = nil
        }

        /// Clears every table and test hook. Hosted tests call it in `tearDown`.
        func resetForTesting() {
            testingPin = nil
            testingUsesKeyWindowOverride = false
            testingKeyWindow = nil
            testingAppIsActive = nil
            for observer in closeObservers.values {
                NotificationCenter.default.removeObserver(observer)
            }
            closeObservers = [:]
            facades = [:]
            facadeOrder = []
            windowsByFacade = [:]
            noticeOwners = [:]
            claimedOwners = [:]
            closingFacades = []
            focusedWindowState = nil
            WorkspaceSceneReopener.shared.resetForTesting()
            WorkspaceWindowRequests.shared.resetForTesting()
            PendingWindowFocus.shared.cancel()
            objectWillChange.send()
        }
    #endif

    private func isTracked(_ facade: AppState) -> Bool {
        facades[ObjectIdentifier(facade)]?.facade === facade
    }

    /// False for a retired scene, whose window `attach` closes.
    func isCurrentOwnerClaim(_ token: UUID, facade: AppState) -> Bool {
        guard let claim = claimedOwners[ObjectIdentifier(facade)], claim.facade === facade else {
            return false
        }
        return claim.token == token
    }

    /// `close` does not ask `windowShouldClose`, matching a refused sibling. No close
    /// observer is installed, so this window cannot release the replacement claim.
    private func closeRetiredOwnerScene(_ window: NSWindow) {
        Task { @MainActor [weak window] in
            window?.close()
        }
    }

    private var facadesInOrder: [AppState] {
        prune()
        return facadeOrder.compactMap { facades[$0]?.facade }
    }

    private var isAppActive: Bool {
        #if DEBUG
            if let testingAppIsActive { return testingAppIsActive }
        #endif
        return NSApp.isActive
    }

    private func routedKeyWindow() -> NSWindow? {
        #if DEBUG
            if testingUsesKeyWindowOverride {
                return testingKeyWindow
            }
        #endif
        return NSApp.keyWindow
    }

    /// Drops released façades and everything keyed by their identifiers, so a reused address
    /// never inherits a window, close observer, notice, or owner claim.
    private func prune() {
        for (identifier, box) in facades where box.facade == nil {
            if let observer = closeObservers.removeValue(forKey: identifier) {
                NotificationCenter.default.removeObserver(observer)
            }
            facades[identifier] = nil
        }
        facadeOrder.removeAll { facades[$0]?.facade == nil }
        windowsByFacade = windowsByFacade.filter { facades[$0.key]?.facade != nil }
        for identifier in closeObservers.keys where facades[identifier] == nil {
            if let observer = closeObservers.removeValue(forKey: identifier) {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        claimedOwners = claimedOwners.filter { $0.value.facade != nil }
        noticeOwners = noticeOwners.filter { $0.value.facade != nil }
        closingFacades = closingFacades.filter { facades[$0]?.facade != nil }
    }

    private func noteKeyChange(resigned window: NSWindow?) {
        objectWillChange.send()
        guard let window, let facade = facade(for: window) else { return }
        facade.flushAutosaveAfterWindowResignedKey()
    }
}
