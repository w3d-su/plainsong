import AppKit
import Foundation

@MainActor
enum WindowOpenAdmission {
    private struct Decision { weak var window: WindowState?; let admits: Bool }

    #if DEBUG
        static var testingBypass = false
    #endif

    static var admitsLaterScenes: Bool {
        #if DEBUG
            testingBypass
        #else
            false
        #endif
    }

    private static var decisions: [ObjectIdentifier: Decision] = [:]

    static func set(_ window: WindowState, admits: Bool) {
        decisions = decisions.filter { $0.value.window != nil }
        decisions[ObjectIdentifier(window)] = Decision(window: window, admits: admits)
    }

    static func admits(_ window: WindowState) -> Bool {
        guard let decision = decisions[ObjectIdentifier(window)], decision.window === window else { return false }
        return decision.admits
    }

    static func forget(_ window: WindowState) {
        decisions[ObjectIdentifier(window)] = nil
    }

    #if DEBUG
        static func resetForTesting() {
            testingBypass = false
            decisions = decisions.filter { $0.value.window != nil }
        }
    #endif
}

@MainActor
final class KeyWindowRouter: ObservableObject {
    static let shared = KeyWindowRouter()

    #if DEBUG
        weak var testingPin: AppState?
        var testingUsesKeyWindowOverride = false
        weak var testingKeyWindow: NSWindow?
    #endif

    private struct FacadeBox { weak var facade: AppState? }
    private struct OwnerClaim { weak var facade: AppState?; let token: UUID }
    private struct WindowBox { weak var window: NSWindow? }

    private var facades: [ObjectIdentifier: FacadeBox] = [:]
    private var facadeOrder: [ObjectIdentifier] = []
    private var windowsByFacade: [ObjectIdentifier: WindowBox] = [:]
    private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var noticeOwners: [UUID: FacadeBox] = [:]
    private var claimedOwners: [ObjectIdentifier: OwnerClaim] = [:]
    private var closedOwners: [ObjectIdentifier: FacadeBox] = [:]
    private var closedOwnersNeedingPromptRestore: Set<ObjectIdentifier> = []
    private var resignObserver: NSObjectProtocol?
    private var becomeObserver: NSObjectProtocol?
    private(set) weak var focusedWindowState: WindowState?

    private init() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { notification in
            let window = notification.object as? NSWindow
            MainActor.assumeIsolated { KeyWindowRouter.shared.noteKeyChange(resigned: window) }
        }
        becomeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { KeyWindowRouter.shared.objectWillChange.send() } }
    }

    static func disableAutomaticWindowTabbing() {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func isOwnerClaimed(_ owner: AppState) -> Bool {
        claimedOwners[ObjectIdentifier(owner)]?.facade === owner
    }

    func claimOwner(_ owner: AppState) -> UUID? {
        prune()
        let id = ObjectIdentifier(owner)
        guard claimedOwners[id]?.facade !== owner else { return nil }
        let token = UUID()
        claimedOwners[id] = OwnerClaim(facade: owner, token: token)
        WorkspaceSceneReopener.shared.remember(owner)
        track(owner)
        if closedOwnersNeedingPromptRestore.remove(id) != nil {
            closedOwners[id] = nil
            owner.handlePreferencesChanged()
            owner.restoreRecoveryPrompt(for: owner.shownSession)
        }
        return token
    }

    func releaseUnattachedClaim(_ owner: AppState) {
        prune()
        let id = ObjectIdentifier(owner)
        guard claimedOwners[id]?.facade === owner, !hasAttachedWindow(owner) else { return }
        claimedOwners[id] = nil
    }

    func track(_ facade: AppState) {
        prune()
        let id = ObjectIdentifier(facade)
        if facades[id]?.facade !== facade {
            facadeOrder.removeAll { $0 == id }
            facadeOrder.append(id)
        }
        facades[id] = FacadeBox(facade: facade)
    }

    func attach(_ window: NSWindow, to facade: AppState, ownerClaimToken: UUID? = nil) {
        if let ownerClaimToken, !isCurrentOwnerClaim(ownerClaimToken, facade: facade) {
            Task { @MainActor [weak window] in window?.close() }
            return
        }
        let id = ObjectIdentifier(facade)
        if isTracked(facade), windowsByFacade[id]?.window === window {
            if WindowOpenAdmission.admits(facade.windowState) { WorkspaceSceneReopener.shared.noteAttached(facade) }
            return
        }
        track(facade)
        window.tabbingMode = .disallowed
        if let existing = closeObservers[id] { NotificationCenter.default.removeObserver(existing) }
        windowsByFacade[id] = WindowBox(window: window)
        _ = WindowCloseInterceptor.install(on: window)
        closeObservers[id] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak facade] _ in
            MainActor.assumeIsolated {
                guard let facade else { return }
                KeyWindowRouter.shared.closeFacade(facade)
            }
        }
        objectWillChange.send()
        guard WindowOpenAdmission.admits(facade.windowState) else {
            Task { @MainActor [weak window] in window?.close() }
            return
        }
        WorkspaceSceneReopener.shared.noteAttached(facade)
    }

    func isHome(_ facade: AppState) -> Bool {
        home(for: facade.registry) === facade
    }

    func home(for registry: AppDocumentRegistry) -> AppState? {
        facades(in: registry).first { WindowOpenAdmission.admits($0.windowState) }
    }

    func hasAttachedWindow(_ facade: AppState) -> Bool {
        windowsByFacade[ObjectIdentifier(facade)]?.window != nil
    }

    func attachedWindow(for facade: AppState) -> NSWindow? {
        windowsByFacade[ObjectIdentifier(facade)]?.window
    }

    func closedOwner(for registry: AppDocumentRegistry) -> AppState? {
        prune()
        return closedOwners.values.compactMap(\.facade).first { $0.registry === registry }
    }

    func hasAttachedWindow(_ window: WindowState) -> Bool {
        facadesInOrder.first { $0.windowState === window }.map(hasAttachedWindow(_:)) ?? false
    }

    func peers(of facade: AppState) -> [AppState] {
        facades(in: facade.registry)
    }

    func facades(in registry: AppDocumentRegistry) -> [AppState] {
        facadesInOrder.filter { $0.registry === registry }
    }

    var firstLiveFacade: AppState? {
        facadesInOrder.first
    }

    func menuTarget(defaultFacade: AppState?) -> AppState? {
        prune()
        #if DEBUG
            if let testingPin { return testingPin }
        #endif
        if let key = routedKeyWindow() { return facade(for: key.sheetParent ?? key.parent ?? key) }
        if let defaultFacade { return defaultFacade }
        let admitting = facadesInOrder.filter { WindowOpenAdmission.admits($0.windowState) }
        return admitting.count == 1 ? admitting.first : nil
    }

    func facade(for window: NSWindow?) -> AppState? {
        guard let window else { return nil }
        return facadesInOrder.first { windowsByFacade[ObjectIdentifier($0)]?.window === window }
    }

    func facadeForExternalOpen(fallback: AppState) -> AppState {
        let admitting = facades(in: fallback.registry).filter { WindowOpenAdmission.admits($0.windowState) }
        for window in NSApp.orderedWindows {
            if let facade = facade(for: window), admitting.contains(where: { $0 === facade }) { return facade }
        }
        if let home = home(for: fallback.registry), admitting.contains(where: { $0 === home }) { return home }
        return admitting.first ?? fallback
    }

    func focus(_ window: WindowState) {
        focusedWindowState = window
        guard let facade = facadesInOrder.first(where: { $0.windowState === window }),
              let host = windowsByFacade[ObjectIdentifier(facade)]?.window,
              NSApp.isActive
        else { return }
        host.makeKeyAndOrderFront(nil)
    }

    func closeAttachedWindow(of facade: AppState) {
        windowsByFacade[ObjectIdentifier(facade)]?.window?.performClose(nil)
    }

    func routeNotice(_ id: UUID, owner: AppState) {
        noticeOwners[id] = FacadeBox(facade: owner)
    }

    func forgetNotice(_ id: UUID) {
        noticeOwners[id] = nil
    }

    func noticeFacade(for id: UUID, registry: AppDocumentRegistry) -> AppState? {
        prune()
        if let owner = noticeOwners[id]?.facade, owner.registry === registry, isTracked(owner) { return owner }
        return home(for: registry)
    }

    func closeFacade(_ facade: AppState) {
        let id = ObjectIdentifier(facade)
        guard isTracked(facade) || windowsByFacade[id] != nil else { return }
        if isHome(facade) { facade.moveCurrentAutosaveToBackground(for: facade.shownSession) }
        let next = peers(of: facade).first { $0 !== facade && WindowOpenAdmission.admits($0.windowState) }
        if let error = facade.windowState.presentedError, let next {
            next.windowState.presentedError = error; facade.windowState.presentedError = nil
        }
        for (noticeID, owner) in noticeOwners where owner.facade === facade {
            noticeOwners[noticeID] = next.map { FacadeBox(facade: $0) }
        }
        if let observer = closeObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
        facade.windowState.externalChangePrompt = nil
        facade.windowState.missingFilePrompt = nil
        facade.windowState.indeterminateFileWriteReconciliationPrompt = nil
        if claimedOwners.removeValue(forKey: id)?.facade === facade {
            closedOwners[id] = FacadeBox(facade: facade)
            closedOwnersNeedingPromptRestore.insert(id)
        } else {
            facade.registry.unregister(facade.windowState)
            WindowOpenAdmission.forget(facade.windowState)
        }
        facades[id] = nil
        windowsByFacade[id] = nil
        facadeOrder.removeAll { $0 == id }
        objectWillChange.send()
    }

    #if DEBUG
        func resetForTesting() {
            testingPin = nil; testingUsesKeyWindowOverride = false; testingKeyWindow = nil
            for observer in closeObservers.values {
                NotificationCenter.default.removeObserver(observer)
            }
            closeObservers = [:]; facades = [:]; facadeOrder = []
            windowsByFacade = [:]; noticeOwners = [:]; claimedOwners = [:]
            closedOwners = [:]; closedOwnersNeedingPromptRestore = []; focusedWindowState = nil
            WorkspaceSceneReopener.shared.resetForTesting()
            objectWillChange.send()
        }
    #endif

    private func isTracked(_ facade: AppState) -> Bool {
        facades[ObjectIdentifier(facade)]?.facade === facade
    }

    private func isCurrentOwnerClaim(_ token: UUID, facade: AppState) -> Bool {
        guard let claim = claimedOwners[ObjectIdentifier(facade)], claim.facade === facade else { return false }
        return claim.token == token
    }

    private var facadesInOrder: [AppState] {
        prune(); return facadeOrder.compactMap { facades[$0]?.facade }
    }

    private func routedKeyWindow() -> NSWindow? {
        #if DEBUG
            if testingUsesKeyWindowOverride { return testingKeyWindow }
        #endif
        return NSApp.keyWindow
    }

    private func prune() {
        for (id, box) in facades where box.facade == nil {
            if let observer = closeObservers
                .removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
            facades[id] = nil
        }
        facadeOrder.removeAll { facades[$0]?.facade == nil }
        windowsByFacade = windowsByFacade.filter { facades[$0.key]?.facade != nil }
        for id in closeObservers.keys where facades[id] == nil {
            if let observer = closeObservers
                .removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
        }
        claimedOwners = claimedOwners.filter { $0.value.facade != nil }
        closedOwners = closedOwners.filter { $0.value.facade != nil }
        noticeOwners = noticeOwners.filter { $0.value.facade != nil }
    }

    private func noteKeyChange(resigned window: NSWindow?) {
        objectWillChange.send()
        if let window, let facade = facade(for: window) { facade.flushAutosaveAfterWindowResignedKey() }
    }
}
