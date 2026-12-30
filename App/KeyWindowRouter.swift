import AppKit
import Foundation
import os

private struct WeakBox<T: AnyObject> { weak var value: T? }

@MainActor enum WindowOpenAdmission {
    fileprivate static var decisions: [ObjectIdentifier: (box: WeakBox<WindowState>, admits: Bool)] = [:]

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
}

@MainActor final class WindowFacadeHolder: ObservableObject {
    let facade: AppState, ownerClaimToken: UUID?

    init(owner: AppState) {
        let router = KeyWindowRouter.shared; router.prune(); let id = ObjectIdentifier(owner)
        if router.claimedOwners[id]?.box.value !== owner {
            let token = UUID(); router.claimedOwners[id] = (WeakBox(value: owner), token)
            WorkspaceSceneReopener.shared.remember(owner); router.track(owner)
            if router.closedOwnersNeedingRestore.remove(id) != nil {
                router.closedOwners[id] = nil; owner.handlePreferencesChanged()
                owner.restoreRecoveryPrompt(for: owner.shownSession)
            }
            facade = owner; ownerClaimToken = token
        } else {
            var admits = false
            #if DEBUG
                admits = WindowOpenAdmission.testingBypass
            #endif
            facade = owner.makeSiblingFacade(admitsFileOperations: admits); ownerClaimToken = nil
        }
    }
}

@MainActor final class WorkspaceSceneReopener {
    static let shared = WorkspaceSceneReopener(), sceneID = "workspace"
    private static let openTimeout: Duration = .seconds(3)

    private(set) weak var knownOwner: AppState?
    private var openScene: (() -> Void)?, pendingFileCommand: ((AppState) -> Void)?
    private var pendingPresentations: [(AppState) -> Void] = [], firstWorkspaceWindowActions: [() -> Void] = []
    private var opening = false, openGeneration: UInt = 0, lastOpenExpired = false
    private var awaitingFirstScene = true, hasAttachedWorkspaceWindow = false

    private init() {}
    func remember(_ owner: AppState) {
        knownOwner = owner
    }

    func installOpenScene(_ action: @escaping () -> Void) {
        openScene = action
    }

    func performFileCommand(openScene: @escaping () -> Void, action: @escaping (AppState) -> Void) {
        installOpenScene(openScene); let router = KeyWindowRouter.shared
        guard let owner = knownOwner else {
            if let tgt = router.menuTarget(defaultFacade: nil), WindowOpenAdmission.admits(tgt.windowState),
               router.hasAttachedWindow(tgt) { action(tgt) }
            return
        }
        let attached = router.facades(in: owner.registry).filter {
            WindowOpenAdmission.admits($0.windowState) && router.hasAttachedWindow($0)
        }
        if let tgt = router.menuTarget(defaultFacade: nil), attached.contains(where: { $0 === tgt }) {
            action(tgt); return
        }
        if attached.count == 1 { router.focus(attached[0].windowState); action(attached[0]); return }
        if attached.count > 1 { return }; enqueue(fileCommand: action, owner: owner)
    }

    func reopenShowing(_ error: AppStateUserVisibleError) -> Bool {
        guard openScene != nil, let owner = knownOwner else { return false }; let router = KeyWindowRouter.shared
        if let home = router.home(for: owner.registry), router.hasAttachedWindow(home) {
            home.windowState.presentedError = error; router.focus(home.windowState); return true
        }
        enqueue(presentation: { $0.windowState.presentedError = error; router.focus($0.windowState) }, owner: owner)
        return true
    }

    func afterFirstWorkspaceWindow(_ action: @escaping () -> Void) {
        if hasAttachedWorkspaceWindow { action() } else { firstWorkspaceWindowActions.append(action) }
    }

    func noteAttached(_ facade: AppState) {
        awaitingFirstScene = false
        if !hasAttachedWorkspaceWindow, WindowOpenAdmission.admits(facade.windowState) {
            hasAttachedWorkspaceWindow = true
            let acts = firstWorkspaceWindowActions; firstWorkspaceWindowActions.removeAll(); acts.forEach { $0() }
        }
        guard facade === knownOwner, WindowOpenAdmission.admits(facade.windowState) else { return }
        lastOpenExpired = false; guard opening else { return }; openGeneration &+= 1; opening = false
        let cmd = pendingFileCommand, pres = pendingPresentations
        pendingFileCommand = nil; pendingPresentations.removeAll(); pres.forEach { $0(facade) }; cmd?(facade)
    }

    func noteLaunchSettled() {
        guard awaitingFirstScene else { return }; awaitingFirstScene = false
        if opening, let owner = knownOwner, canRequestScene(for: owner) { openScene?() }
    }

    #if DEBUG
        func resetForTesting() {
            knownOwner = nil; openScene = nil; pendingFileCommand = nil; pendingPresentations.removeAll()
            opening = false; openGeneration &+= 1; lastOpenExpired = false; awaitingFirstScene = true
            firstWorkspaceWindowActions.removeAll(); hasAttachedWorkspaceWindow = false
        }

        func expireOpeningForTesting() {
            expireOpening(generation: openGeneration)
        }
    #endif

    private func enqueue(
        fileCommand: ((AppState) -> Void)? = nil, presentation: ((AppState) -> Void)? = nil, owner: AppState
    ) {
        if let fileCommand { pendingFileCommand = fileCommand }
        if let presentation { pendingPresentations.append(presentation) }
        let shouldOpen = !opening && !awaitingFirstScene && canRequestScene(for: owner)
        if !opening {
            opening = true; openGeneration &+= 1; let gen = openGeneration
            Task { @MainActor in try? await Task.sleep(for: Self.openTimeout); self.expireOpening(generation: gen) }
        }
        if shouldOpen { openScene?() }
    }

    private func expireOpening(generation: UInt) {
        guard opening, openGeneration == generation else { return }
        opening = false; pendingFileCommand = nil; pendingPresentations.removeAll()
        lastOpenExpired = true; awaitingFirstScene = false
        if let owner = knownOwner {
            let router = KeyWindowRouter.shared; router.prune(); let id = ObjectIdentifier(owner)
            if router.claimedOwners[id]?.box.value === owner, !router.hasAttachedWindow(owner) {
                router.claimedOwners[id] = nil
            }
        }
    }

    private func canRequestScene(for owner: AppState) -> Bool {
        let router = KeyWindowRouter.shared
        let anyOpen = router.facades(in: owner.registry).contains {
            WindowOpenAdmission.admits($0.windowState) && router.hasAttachedWindow($0)
        }
        return !anyOpen && (!router.isOwnerClaimed(owner) || lastOpenExpired)
    }
}

@MainActor final class WindowCloseInterceptor: NSObject, NSWindowDelegate {
    private let delegateStorage = OSAllocatedUnfairLock<NSWindowDelegate?>(uncheckedState: nil)
    private(set) nonisolated var forwarded: NSWindowDelegate? {
        get { delegateStorage.withLockUnchecked { $0 } }
        set { var prev = newValue; delegateStorage.withLockUnchecked { swap(&$0, &prev) } }
    }

    var vetoesClose = false, defersClose = false
    deinit { forwarded = nil }

    static func install(on window: NSWindow) -> WindowCloseInterceptor {
        if let existing = window.delegate as? WindowCloseInterceptor { return existing }
        let ic = WindowCloseInterceptor(); ic.forwarded = window.delegate; window.delegate = ic
        objc_setAssociatedObject(window, &closeInterceptorKey, ic, .OBJC_ASSOCIATION_RETAIN); return ic
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if vetoesClose { return false }; if defersClose { defersClose = false; return false }
        guard let forwarded,
              forwarded.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) else { return true }
        return forwarded.windowShouldClose?(sender) ?? true
    }

    func windowWillClose(_ notification: Notification) {
        if forwarded?.responds(to: #selector(NSWindowDelegate.windowWillClose(_:))) == true {
            forwarded?.windowWillClose?(notification)
        }
        guard let window = notification.object as? NSWindow else { return }
        Task { @MainActor [weak window] in
            if let window, window.delegate === self {
                window.delegate = self.forwarded
                objc_setAssociatedObject(window, &closeInterceptorKey, nil, .OBJC_ASSOCIATION_RETAIN)
            }
            self.forwarded = nil
        }
    }

    override func responds(to sel: Selector!) -> Bool {
        sel == #selector(NSWindowDelegate.windowShouldClose(_:))
            || super.responds(to: sel) || (forwarded?.responds(to: sel) ?? false)
    }

    override func forwardingTarget(for sel: Selector!) -> Any? {
        sel == #selector(NSWindowDelegate.windowShouldClose(_:)) ? nil : forwarded
    }
}

private nonisolated(unsafe) var closeInterceptorKey: UInt8 = 0

@MainActor final class KeyWindowRouter: ObservableObject {
    static let shared = KeyWindowRouter()

    #if DEBUG
        weak var testingPin: AppState?, testingKeyWindow: NSWindow?
        var testingUsesKeyWindowOverride = false
    #endif

    private struct Entry { weak var facade: AppState?, window: NSWindow?; var closeObs: NSObjectProtocol? }

    private var entries: [ObjectIdentifier: Entry] = [:], facadeOrder: [ObjectIdentifier] = []
    fileprivate var closedOwners: [ObjectIdentifier: WeakBox<AppState>] = [:]
    private var noticeOwners: [UUID: WeakBox<AppState>] = [:]
    fileprivate var claimedOwners: [ObjectIdentifier: (box: WeakBox<AppState>, token: UUID)] = [:]
    fileprivate var closedOwnersNeedingRestore: Set<ObjectIdentifier> = []
    private(set) weak var focusedWindowState: WindowState?

    private init() {
        let nc = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            _ = nc.addObserver(forName: name, object: nil, queue: .main) { note in
                let win = name == NSWindow.didResignKeyNotification ? note.object as? NSWindow : nil
                MainActor.assumeIsolated {
                    Self.shared.objectWillChange.send()
                    if let win { Self.shared.facade(for: win)?.flushAutosaveAfterWindowResignedKey() }
                }
            }
        }
    }

    func isOwnerClaimed(_ owner: AppState) -> Bool {
        claimedOwners[ObjectIdentifier(owner)]?.box.value === owner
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
        ) { [weak facade] _ in MainActor.assumeIsolated { if let facade { Self.shared.closeFacade(facade) } } }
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

    func focus(_ window: WindowState) {
        focusedWindowState = window
        guard let fac = facadesInOrder.first(where: { $0.windowState === window }),
              let host = entries[ObjectIdentifier(fac)]?.window, NSApp.isActive else { return }
        host.makeKeyAndOrderFront(nil)
    }

    func routeNotice(_ id: UUID, owner: AppState?) {
        noticeOwners[id] = owner.map(WeakBox.init)
    }

    func noticeFacade(for id: UUID, registry: AppDocumentRegistry) -> AppState? {
        prune()
        if let owner = noticeOwners[id]?.value, owner.registry === registry,
           entries[ObjectIdentifier(owner)]?.facade === owner { return owner }
        return home(for: registry)
    }

    func closeFacade(_ facade: AppState) {
        let id = ObjectIdentifier(facade)
        guard let ent = entries[id], ent.facade === facade || ent.window != nil else { return }
        if isHome(facade) { facade.moveCurrentAutosaveToBackground(for: facade.shownSession) }
        let next = facades(in: facade.registry).first { $0 !== facade && WindowOpenAdmission.admits($0.windowState) }
        if let err = facade.windowState.presentedError, let next {
            next.windowState.presentedError = err; facade.windowState.presentedError = nil
        }
        noticeOwners.filter { $0.value.value === facade }.keys.forEach { noticeOwners[$0] = next.map(WeakBox.init) }
        if let obs = ent.closeObs { NotificationCenter.default.removeObserver(obs) }
        facade.windowState.clearAllFilePrompts(); facade.windowState.indeterminateFileWriteReconciliationPrompt = nil
        if claimedOwners.removeValue(forKey: id)?.box.value === facade {
            closedOwners[id] = WeakBox(value: facade); closedOwnersNeedingRestore.insert(id)
        } else {
            facade.registry.unregister(facade.windowState)
            WindowOpenAdmission.decisions[ObjectIdentifier(facade.windowState)] = nil
        }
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

    fileprivate func prune() {
        for (id, ent) in entries where ent.facade == nil {
            if let obs = ent.closeObs { NotificationCenter.default.removeObserver(obs) }; entries[id] = nil
        }
        facadeOrder.removeAll { entries[$0] == nil }
        claimedOwners = claimedOwners.filter { $0.value.box.value != nil }
        closedOwners = closedOwners.filter { $0.value.value != nil }
        noticeOwners = noticeOwners.filter { $0.value.value != nil }
    }
}
