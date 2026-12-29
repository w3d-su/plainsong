import AppKit
import Foundation

private struct WeakBox<T: AnyObject> { weak var value: T? }

@MainActor enum WindowOpenAdmission {
    private static var decisions: [ObjectIdentifier: (box: WeakBox<WindowState>, admits: Bool)] = [:]

    #if DEBUG
        static var testingBypass = false
        static func resetForTesting() {
            testingBypass = false; decisions = decisions.filter { $0.value.box.value != nil }
        }
    #endif

    static func set(_ window: WindowState, admits: Bool) {
        decisions = decisions.filter { $0.value.box.value != nil }
        decisions[ObjectIdentifier(window)] = (WeakBox(value: window), admits)
    }

    static func admits(_ window: WindowState) -> Bool {
        decisions[ObjectIdentifier(window)].map { $0.box.value === window && $0.admits } ?? false
    }

    static func forget(_ window: WindowState) {
        decisions[ObjectIdentifier(window)] = nil
    }
}

@MainActor final class KeyWindowRouter: ObservableObject {
    static let shared = KeyWindowRouter()

    #if DEBUG
        weak var testingPin: AppState?, testingKeyWindow: NSWindow?
        var testingUsesKeyWindowOverride = false
    #endif

    private struct Entry { weak var facade: AppState?, window: NSWindow?; var closeObs: NSObjectProtocol? }

    private var entries: [ObjectIdentifier: Entry] = [:], facadeOrder: [ObjectIdentifier] = []
    private var closedOwners: [ObjectIdentifier: WeakBox<AppState>] = [:], noticeOwners: [UUID: WeakBox<AppState>] = [:]
    private var claimedOwners: [ObjectIdentifier: (box: WeakBox<AppState>, token: UUID)] = [:]
    private var closedOwnersNeedingRestore: Set<ObjectIdentifier> = []
    private(set) weak var focusedWindowState: WindowState?

    private init() {
        let nc = NotificationCenter.default
        _ = nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { note in
            let win = note.object as? NSWindow
            MainActor.assumeIsolated {
                Self.shared.objectWillChange.send()
                if let win, let fac = Self.shared.facade(for: win) { fac.flushAutosaveAfterWindowResignedKey() }
            }
        }
        _ = nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.shared.objectWillChange.send() }
        }
    }

    func isOwnerClaimed(_ owner: AppState) -> Bool {
        claimedOwners[ObjectIdentifier(owner)]?.box.value === owner
    }

    func claimOwner(_ owner: AppState) -> UUID? {
        prune(); let id = ObjectIdentifier(owner); guard claimedOwners[id]?.box.value !== owner else { return nil }
        let token = UUID(); claimedOwners[id] = (WeakBox(value: owner), token)
        WorkspaceSceneReopener.shared.remember(owner); track(owner)
        if closedOwnersNeedingRestore.remove(id) != nil {
            closedOwners[id] = nil; owner.handlePreferencesChanged()
            owner.restoreRecoveryPrompt(for: owner.shownSession)
        }
        return token
    }

    func releaseUnattachedClaim(_ owner: AppState) {
        prune(); let id = ObjectIdentifier(owner)
        if claimedOwners[id]?.box.value === owner, !hasAttachedWindow(owner) { claimedOwners[id] = nil }
    }

    func track(_ facade: AppState) {
        prune(); let id = ObjectIdentifier(facade)
        if entries[id]?.facade !== facade { facadeOrder.removeAll { $0 == id }; facadeOrder.append(id) }
        var cur = entries[id] ?? Entry(); cur.facade = facade; entries[id] = cur
    }

    func attach(_ window: NSWindow, to facade: AppState, ownerClaimToken: UUID? = nil) {
        let id = ObjectIdentifier(facade)
        if let tok = ownerClaimToken, claimedOwners[id].map({ $0.box.value === facade && $0.token == tok }) != true {
            Task { @MainActor [weak window] in window?.close() }; return
        }
        if entries[id]?.facade === facade, entries[id]?.window === window {
            if WindowOpenAdmission.admits(facade.windowState) { WorkspaceSceneReopener.shared.noteAttached(facade) }
            return
        }
        track(facade); window.tabbingMode = .disallowed
        if let obs = entries[id]?.closeObs { NotificationCenter.default.removeObserver(obs) }
        _ = WindowCloseInterceptor.install(on: window)
        let obs = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak facade] _ in
            MainActor.assumeIsolated { if let facade { Self.shared.closeFacade(facade) } }
        }
        entries[id] = Entry(facade: facade, window: window, closeObs: obs); objectWillChange.send()
        guard WindowOpenAdmission.admits(facade.windowState) else {
            Task { @MainActor [weak window] in window?.close() }; return
        }
        WorkspaceSceneReopener.shared.noteAttached(facade)
    }

    func isHome(_ facade: AppState) -> Bool {
        home(for: facade.registry) === facade
    }

    func home(for reg: AppDocumentRegistry) -> AppState? {
        facades(in: reg).first { WindowOpenAdmission.admits($0.windowState) }
    }

    func hasAttachedWindow(_ facade: AppState) -> Bool {
        entries[ObjectIdentifier(facade)]?.window != nil
    }

    func attachedWindow(for facade: AppState) -> NSWindow? {
        entries[ObjectIdentifier(facade)]?.window
    }

    func closedOwner(for registry: AppDocumentRegistry) -> AppState? {
        prune(); return closedOwners.values.compactMap(\.value).first { $0.registry === registry }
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
            let key = testingUsesKeyWindowOverride ? testingKeyWindow : NSApp.keyWindow
        #else
            let key = NSApp.keyWindow
        #endif
        if let key { return facade(for: key.sheetParent ?? key.parent ?? key) }
        if let defaultFacade { return defaultFacade }
        let admitting = facadesInOrder.filter { WindowOpenAdmission.admits($0.windowState) }
        return admitting.count == 1 ? admitting.first : nil
    }

    func facade(for window: NSWindow?) -> AppState? {
        window.flatMap { win in facadesInOrder.first { entries[ObjectIdentifier($0)]?.window === win } }
    }

    func facadeForExternalOpen(fallback: AppState) -> AppState {
        let admitting = facades(in: fallback.registry).filter { WindowOpenAdmission.admits($0.windowState) }
        for win in NSApp.orderedWindows {
            if let fac = facade(for: win), admitting.contains(where: { $0 === fac }) { return fac }
        }
        if let home = home(for: fallback.registry), admitting.contains(where: { $0 === home }) { return home }
        return admitting.first ?? fallback
    }

    func focus(_ window: WindowState) {
        focusedWindowState = window; guard let fac = facadesInOrder.first(where: { $0.windowState === window }),
                                           let host = entries[ObjectIdentifier(fac)]?.window,
                                           NSApp.isActive else { return }
        host.makeKeyAndOrderFront(nil)
    }

    func routeNotice(_ id: UUID, owner: AppState) {
        noticeOwners[id] = WeakBox(value: owner)
    }

    func forgetNotice(_ id: UUID) {
        noticeOwners[id] = nil
    }

    func noticeFacade(for id: UUID, registry: AppDocumentRegistry) -> AppState? {
        prune(); if let owner = noticeOwners[id]?.value, owner.registry === registry,
                    entries[ObjectIdentifier(owner)]?.facade === owner { return owner }
        return home(for: registry)
    }

    func closeFacade(_ facade: AppState) {
        let id = ObjectIdentifier(facade)
        guard let ent = entries[id], ent.facade === facade || ent.window != nil else { return }
        if isHome(facade) { facade.moveCurrentAutosaveToBackground(for: facade.shownSession) }
        let next = peers(of: facade).first { $0 !== facade && WindowOpenAdmission.admits($0.windowState) }
        if let err = facade.windowState.presentedError, let next {
            next.windowState.presentedError = err; facade.windowState.presentedError = nil
        }
        noticeOwners.filter { $0.value.value === facade }.keys.forEach { noticeOwners[$0] = next.map(WeakBox.init) }
        if let obs = ent.closeObs { NotificationCenter.default.removeObserver(obs) }
        facade.windowState.clearAllFilePrompts(); facade.windowState.indeterminateFileWriteReconciliationPrompt = nil
        if claimedOwners.removeValue(forKey: id)?.box.value === facade {
            closedOwners[id] = WeakBox(value: facade); closedOwnersNeedingRestore.insert(id)
        } else { facade.registry.unregister(facade.windowState); WindowOpenAdmission.forget(facade.windowState) }
        entries[id] = nil; facadeOrder.removeAll { $0 == id }; objectWillChange.send()
    }

    #if DEBUG
        func resetForTesting() {
            testingPin = nil; testingUsesKeyWindowOverride = false; testingKeyWindow = nil
            entries.values.compactMap(\.closeObs).forEach(NotificationCenter.default.removeObserver)
            entries = [:]; facadeOrder = []; noticeOwners = [:]; claimedOwners = [:]; closedOwners = [:]
            closedOwnersNeedingRestore = []; focusedWindowState = nil
            WorkspaceSceneReopener.shared.resetForTesting(); objectWillChange.send()
        }
    #endif

    private var facadesInOrder: [AppState] {
        prune(); return facadeOrder.compactMap { entries[$0]?.facade }
    }

    private func prune() {
        for (id, ent) in entries where ent.facade == nil {
            if let obs = ent.closeObs { NotificationCenter.default.removeObserver(obs) }; entries[id] = nil
        }
        facadeOrder.removeAll { entries[$0] == nil }
        claimedOwners = claimedOwners.filter { $0.value.box.value != nil }
        closedOwners = closedOwners.filter { $0.value.value != nil }
        noticeOwners = noticeOwners.filter { $0.value.value != nil }
    }
}
