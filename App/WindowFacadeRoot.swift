import AppKit
import SwiftUI

/// One workspace scene. A scene gets the app-owned façade whenever no open scene shows it,
/// including after its window closed (Dock reopen, Finder open). Every scene opened while the
/// owner is shown (New Window, a WD7 open) gets its own admitted façade, window state, and
/// root context on the same registry, so it never mirrors another window (PR D2). A scene
/// SwiftUI makes for a Finder, Dock, or `open -a` event becomes that open's new window, or
/// closes as it attaches when another window takes the open (`openExternalURL`).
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
            facade = owner.makeSiblingFacade(admitsFileOperations: true)
            ownerClaimToken = nil
        }
        // New Window and WD7 opens wait for the next scene (`WorkspaceWindowRequests`).
        WorkspaceWindowRequests.shared.claimNextRequest(for: facade, ownerClaimToken: ownerClaimToken)
    }

    /// Finder, the Dock, and `open -a` (§5.2). Because close interception wraps every
    /// workspace window's delegate, SwiftUI delivers each such event to a new scene before its
    /// window attaches. That scene is passed on as the event's scene: it becomes WD7's new
    /// window, or closes as it attaches when another window takes the open. A retired owner
    /// scene is not passed: `attach` closes its window before any request could run. A URL
    /// that reaches an attached window follows the frontmost window, as before. Known limit:
    /// an OS that delivers the URL after attach leaves that window empty when WD1 or a
    /// refusal sends the open elsewhere.
    ///
    /// `openScene` is SwiftUI's `openWindow`. At launch a URL arrives before any scene has
    /// appeared and installed it, and without it a second file replaces the first.
    func openExternalURL(_ url: URL, openScene: (() -> Void)? = nil) {
        if let openScene {
            WorkspaceSceneReopener.shared.installOpenScene(openScene)
        }
        let router = KeyWindowRouter.shared
        let isRetired = ownerClaimToken.map { !router.isCurrentOwnerClaim($0, facade: facade) } ?? false
        guard !isRetired, !router.hasAttachedWindow(facade), WindowOpenAdmission.admits(facade.windowState) else {
            facade.openExternalFile(url)
            return
        }
        facade.openExternalFile(url, from: ExternalEventScene(facade: facade, ownerClaimToken: ownerClaimToken))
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
                holder.openExternalURL(url) { openWindow(id: WorkspaceSceneReopener.sceneID) }
            }
            .onAppear {
                WorkspaceSceneReopener.shared.installOpenScene {
                    openWindow(id: WorkspaceSceneReopener.sceneID)
                }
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

    /// SwiftUI's `openWindow` for the workspace group, once a scene or command installed it.
    var sceneOpener: (() -> Void)? {
        openScene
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
            {
                action(target)
            }
            return
        }
        let admitting = admittingFacades(of: owner)
        let attached = admitting.filter { KeyWindowRouter.shared.hasAttachedWindow($0) }
        if let target = KeyWindowRouter.shared.menuTarget(defaultFacade: nil),
           attached.contains(where: { $0 === target })
        {
            action(target)
            return
        }
        // Settings or About may be key. New, Open, and Open Recent still use the only
        // workspace window, and come forward so the result is not left behind it.
        if attached.count == 1 {
            let facade = attached[0]
            KeyWindowRouter.shared.focus(facade.windowState)
            action(facade)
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
            home.presentedError = error
            KeyWindowRouter.shared.focus(home.windowState)
            return true
        }
        enqueue(presentation: { facade in
            facade.presentedError = error
            KeyWindowRouter.shared.focus(facade.windowState)
        }, owner: owner)
        return true
    }

    /// Runs `action` now if a workspace window has attached, otherwise at the first attach.
    func afterFirstWorkspaceWindow(_ action: @escaping () -> Void) {
        if hasAttachedWorkspaceWindow {
            action()
        } else {
            firstWorkspaceWindowActions.append(action)
        }
    }

    func noteAttached(_ facade: AppState) {
        awaitingFirstScene = false
        if !hasAttachedWorkspaceWindow, WindowOpenAdmission.admits(facade.windowState) {
            hasAttachedWorkspaceWindow = true
            let actions = firstWorkspaceWindowActions
            firstWorkspaceWindowActions.removeAll()
            for action in actions {
                action()
            }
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
        for presentation in presentations {
            presentation(facade)
        }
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
        if let fileCommand {
            pendingFileCommand = fileCommand
        }
        if let presentation {
            pendingPresentations.append(presentation)
        }
        let shouldOpen = !opening && !awaitingFirstScene && canRequestScene(for: owner)
        if !opening {
            opening = true
            armOpenTimeout()
        }
        if shouldOpen {
            openScene?()
        }
    }

    private func armOpenTimeout() {
        openGeneration &+= 1
        let generation = openGeneration
        Task { @MainActor in
            try? await Task.sleep(for: Self.openTimeout)
            self.expireOpening(generation: generation)
        }
    }

    private func expireOpening(generation: UInt) {
        guard opening, openGeneration == generation else { return }
        opening = false
        pendingFileCommand = nil
        pendingPresentations.removeAll()
        lastOpenExpired = true
        awaitingFirstScene = false
        // The scene that claimed the owner but never attached still holds the claim.
        // Release it so the retry can claim the owner, and leave that scene's token
        // stale so its late window cannot share the owner with the retry.
        if let owner = retainedOwner {
            KeyWindowRouter.shared.releaseUnattachedClaim(owner)
        }
    }

    private func admittingFacades(of owner: AppState) -> [AppState] {
        KeyWindowRouter.shared.facades(in: owner.registry).filter {
            WindowOpenAdmission.admits($0.windowState)
        }
    }

    private func hasAttachedAdmittingWindow(_ owner: AppState) -> Bool {
        admittingFacades(of: owner).contains { KeyWindowRouter.shared.hasAttachedWindow($0) }
    }

    private func canRequestScene(for owner: AppState) -> Bool {
        !hasAttachedAdmittingWindow(owner)
            && (!KeyWindowRouter.shared.isOwnerClaimed(owner) || lastOpenExpired)
    }
}
