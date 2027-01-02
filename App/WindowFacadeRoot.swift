import AppKit
import os
import SwiftUI

/// One workspace scene. A scene gets the app-owned façade whenever no open scene shows it,
/// including after its window closed (Dock reopen, Finder open). Every scene opened while the
/// owner is shown gets its own window and root context on the same registry. Until PR D2
/// such a scene refuses file and root opens and closes itself once `KeyWindowRouter.attach`
/// sees its window, so it cannot mirror the first window.
@MainActor
final class WindowFacadeHolder: ObservableObject {
    let facade: AppState
    /// Token for a scene that claimed the owner. Nil for a refused sibling.
    /// A retry after the claim expires presents a different token.
    let ownerClaimToken: UUID?

    init(owner: AppState) {
        if let token = KeyWindowRouter.shared.claimOwner(owner) {
            facade = owner
            ownerClaimToken = token
        } else {
            facade = owner.makeSiblingFacade(admitsFileOperations: WindowOpenAdmission.admitsLaterScenes)
            ownerClaimToken = nil
        }
    }
}

private struct WorkspaceOwnerClaimTokenKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// Claim token of the scene being rendered. Nil for previews and hosted roots
    /// that attach a façade directly.
    var workspaceOwnerClaimToken: UUID? {
        get { self[WorkspaceOwnerClaimTokenKey.self] }
        set { self[WorkspaceOwnerClaimTokenKey.self] = newValue }
    }
}

struct WindowFacadeRoot: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var holder: WindowFacadeHolder

    init(owner: AppState) {
        _holder = StateObject(wrappedValue: WindowFacadeHolder(owner: owner))
    }

    var body: some View {
        WorkspaceWindow()
            .environmentObject(holder.facade)
            .environment(\.workspaceOwnerClaimToken, holder.ownerClaimToken)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onOpenURL { url in
                if WindowOpenAdmission.admits(holder.facade.windowState)
                    || KeyWindowRouter.shared.home(for: holder.facade.registry) != nil
                {
                    holder.facade.openExternalFile(url)
                } else {
                    WorkspaceSceneReopener.shared.performFileCommand(
                        openScene: { openWindow(id: WorkspaceSceneReopener.sceneID) },
                        action: { $0.openExternalFile(url) }
                    )
                }
            }
            .onAppear {
                WorkspaceSceneReopener.shared.installOpenScene { openWindow(id: WorkspaceSceneReopener.sceneID) }
            }
    }
}

/// Reopens the one workspace scene when a File command or a Quit refusal has no window
/// to land on. Save, Find, and export keep using `menuTarget` and stay disabled.
@MainActor
final class WorkspaceSceneReopener {
    static let shared = WorkspaceSceneReopener()
    static let sceneID = "workspace"
    /// An `openWindow` that never attaches must not leave every later command queued.
    private static let openTimeout: Duration = .seconds(3)

    private weak var retainedOwner: AppState?
    private var openScene: (() -> Void)?
    /// File commands coalesce. Replaying several of them would stack Open panels.
    private var pendingFileCommand: ((AppState) -> Void)?
    /// Quit refusals stay beside the file command; a later Open must not drop one.
    private var pendingPresentations: [(AppState) -> Void] = []
    private var opening = false
    private var openGeneration: UInt = 0
    private var lastOpenExpired = false
    /// The first SwiftUI scene appears on its own. A command before that attach must
    /// wait for it instead of opening a second scene. Launch clears this on the next
    /// turn if no scene attached, so a missing launch window cannot wait forever.
    private var awaitingFirstScene = true
    /// Work that must not show a window before the launch scene has one, such as
    /// Sparkle's permission prompt. Runs once, at the first admitted attach.
    private var firstWorkspaceWindowActions: [() -> Void] = []
    private var hasAttachedWorkspaceWindow = false

    private init() {}

    var knownOwner: AppState? {
        retainedOwner
    }

    func remember(_ owner: AppState) {
        retainedOwner = owner
    }

    func installOpenScene(_ action: @escaping () -> Void) {
        openScene = action
    }

    /// Runs `action` on the visible workspace window, or opens the workspace scene and
    /// runs it when that owner attaches. Several visible windows and no key window do
    /// not guess and do not open another window.
    func performFileCommand(openScene: @escaping () -> Void, action: @escaping (AppState) -> Void) {
        installOpenScene(openScene)
        guard let owner = retainedOwner else {
            if let target = KeyWindowRouter.shared.menuTarget(defaultFacade: nil),
               WindowOpenAdmission.admits(target.windowState),
               KeyWindowRouter.shared.hasAttachedWindow(target)
            { action(target) }
            return
        }
        let attached = admittingFacades(of: owner).filter { KeyWindowRouter.shared.hasAttachedWindow($0) }
        if let target = KeyWindowRouter.shared.menuTarget(defaultFacade: nil),
           attached.contains(where: { $0 === target })
        {
            action(target)
            return
        }
        // Settings or About may be key. New, Open, and Open Recent still use the only
        // workspace window, and come forward so the result is not left behind it.
        if attached.count == 1 {
            KeyWindowRouter.shared.focus(attached[0].windowState)
            action(attached[0])
            return
        }
        if attached.count > 1 { return }
        enqueue(fileCommand: action, owner: owner)
    }

    /// Shows `error` on a visible home window, or on the owner after its scene is opened
    /// again. Returns false when no opener is installed, so the caller can present locally.
    func reopenShowing(_ error: AppStateUserVisibleError) -> Bool {
        guard openScene != nil, let owner = retainedOwner else { return false }
        if let home = KeyWindowRouter.shared.home(for: owner.registry),
           KeyWindowRouter.shared.hasAttachedWindow(home)
        {
            home.windowState.presentedError = error
            KeyWindowRouter.shared.focus(home.windowState)
            return true
        }
        enqueue(presentation: { facade in
            facade.windowState.presentedError = error
            KeyWindowRouter.shared.focus(facade.windowState)
        }, owner: owner)
        return true
    }

    /// Runs `action` now if a workspace window has attached, otherwise at the first attach.
    func afterFirstWorkspaceWindow(_ action: @escaping () -> Void) {
        if hasAttachedWorkspaceWindow { action() } else { firstWorkspaceWindowActions.append(action) }
    }

    func noteAttached(_ facade: AppState) {
        awaitingFirstScene = false
        if !hasAttachedWorkspaceWindow, WindowOpenAdmission.admits(facade.windowState) {
            hasAttachedWorkspaceWindow = true
            let actions = firstWorkspaceWindowActions
            firstWorkspaceWindowActions.removeAll()
            actions.forEach { $0() }
        }
        guard facade === retainedOwner, WindowOpenAdmission.admits(facade.windowState) else { return }
        lastOpenExpired = false
        guard opening else { return }
        openGeneration &+= 1
        opening = false
        let command = pendingFileCommand
        let presentations = pendingPresentations
        pendingFileCommand = nil
        pendingPresentations.removeAll()
        presentations.forEach { $0(facade) }
        command?(facade)
    }

    /// Called after launch. A claimed owner is still waiting for its scene to attach;
    /// only an unclaimed owner needs a scene request before that wait expires.
    func noteLaunchSettled() {
        guard awaitingFirstScene else { return }
        awaitingFirstScene = false
        guard opening, let owner = retainedOwner, canRequestScene(for: owner) else { return }
        openScene?()
    }

    #if DEBUG
        func resetForTesting() {
            retainedOwner = nil
            openScene = nil
            pendingFileCommand = nil
            pendingPresentations.removeAll()
            opening = false
            openGeneration &+= 1
            lastOpenExpired = false
            awaitingFirstScene = true
            firstWorkspaceWindowActions.removeAll()
            hasAttachedWorkspaceWindow = false
        }

        func expireOpeningForTesting() {
            expireOpening(generation: openGeneration)
        }
    #endif

    private func enqueue(
        fileCommand: ((AppState) -> Void)? = nil,
        presentation: ((AppState) -> Void)? = nil,
        owner: AppState
    ) {
        if let fileCommand { pendingFileCommand = fileCommand }
        if let presentation { pendingPresentations.append(presentation) }
        let shouldOpen = !opening && !awaitingFirstScene && canRequestScene(for: owner)
        if !opening {
            opening = true
            openGeneration &+= 1
            let generation = openGeneration
            Task { @MainActor in
                try? await Task.sleep(for: Self.openTimeout)
                self.expireOpening(generation: generation)
            }
        }
        if shouldOpen { openScene?() }
    }

    private func expireOpening(generation: UInt) {
        guard opening, openGeneration == generation else { return }
        opening = false
        pendingFileCommand = nil
        pendingPresentations.removeAll()
        lastOpenExpired = true
        awaitingFirstScene = false
        if let owner = retainedOwner { KeyWindowRouter.shared.releaseUnattachedClaim(owner) }
    }

    private func admittingFacades(of owner: AppState) -> [AppState] {
        KeyWindowRouter.shared.facades(in: owner.registry).filter { WindowOpenAdmission.admits($0.windowState) }
    }

    private func canRequestScene(for owner: AppState) -> Bool {
        !admittingFacades(of: owner).contains { KeyWindowRouter.shared.hasAttachedWindow($0) }
            && (!KeyWindowRouter.shared.isOwnerClaimed(owner) || lastOpenExpired)
    }
}

/// Wraps the delegate SwiftUI (or AppKit) already installed so `windowShouldClose` can
/// veto or defer a close without replacing the rest of scene teardown.
///
/// Hosted `NSHostingView` windows often have no SwiftUI delegate; WindowGroup does.
/// `install` keeps whichever delegate is current and forwards every other message to it.
///
/// `NSWindow` caches which delegate methods exist when the delegate is set, so the wrapped
/// delegate is held strongly while the window is open: a released one would turn a cached
/// selector into an unrecognized-selector crash. After `windowWillClose` is forwarded, the
/// window gets the wrapped delegate back and the interceptor lets it go, which breaks the
/// window → interceptor → delegate chain.
@MainActor
final class WindowCloseInterceptor: NSObject, NSWindowDelegate {
    // NSObject's forwarding hooks can read the delegate reference without entering the main actor.
    private let delegateStorage = OSAllocatedUnfairLock<NSWindowDelegate?>(uncheckedState: nil)
    private(set) nonisolated var forwarded: NSWindowDelegate? {
        get { delegateStorage.withLockUnchecked { $0 } }
        set {
            var previous = newValue
            delegateStorage.withLockUnchecked { swap(&$0, &previous) }
        }
    }

    /// The next `windowShouldClose` returns false and stays closed until this is cleared.
    var vetoesClose = false
    /// The next `windowShouldClose` returns false once. The caller closes later.
    var defersClose = false

    deinit { forwarded = nil }

    static func install(on window: NSWindow) -> WindowCloseInterceptor {
        if let existing = window.delegate as? WindowCloseInterceptor { return existing }
        let interceptor = WindowCloseInterceptor()
        interceptor.forwarded = window.delegate
        window.delegate = interceptor
        objc_setAssociatedObject(window, &closeInterceptorKey, interceptor, .OBJC_ASSOCIATION_RETAIN)
        return interceptor
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if vetoesClose { return false }
        if defersClose {
            defersClose = false
            return false
        }
        guard let forwarded, forwarded.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) else {
            return true
        }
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

    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(NSWindowDelegate.windowShouldClose(_:)) { return true }
        return super.responds(to: selector) || (forwarded?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        selector == #selector(NSWindowDelegate.windowShouldClose(_:)) ? nil : forwarded
    }
}

private nonisolated(unsafe) var closeInterceptorKey: UInt8 = 0
