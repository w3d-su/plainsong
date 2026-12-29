import AppKit
import os
import SwiftUI

@MainActor final class WindowFacadeHolder: ObservableObject {
    let facade: AppState, ownerClaimToken: UUID?

    init(owner: AppState) {
        if let token = KeyWindowRouter.shared.claimOwner(owner) { facade = owner; ownerClaimToken = token } else {
            var admits = false
            #if DEBUG
                admits = WindowOpenAdmission.testingBypass
            #endif
            facade = owner.makeSiblingFacade(admitsFileOperations: admits); ownerClaimToken = nil
        }
    }
}

struct WindowFacadeRoot: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var holder: WindowFacadeHolder
    init(owner: AppState) {
        _holder = StateObject(wrappedValue: WindowFacadeHolder(owner: owner))
    }

    var body: some View {
        let reopener = WorkspaceSceneReopener.shared
        WorkspaceWindow(ownerClaimToken: holder.ownerClaimToken).environmentObject(holder.facade)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onOpenURL { url in
                let open = { openWindow(id: WorkspaceSceneReopener.sceneID) }
                if WindowOpenAdmission.admits(holder.facade.windowState)
                    || KeyWindowRouter.shared.home(for: holder.facade.registry) != nil
                { holder.facade.openExternalFile(url) } else {
                    reopener.performFileCommand(openScene: open) { $0.openExternalFile(url) }
                }
            }
            .onAppear { reopener.installOpenScene { openWindow(id: WorkspaceSceneReopener.sceneID) } }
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
        if let owner = knownOwner { KeyWindowRouter.shared.releaseUnattachedClaim(owner) }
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
