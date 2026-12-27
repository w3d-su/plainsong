import AppKit
import Foundation

/// The scene SwiftUI made for one Finder, Dock, or `open -a` event, before its window
/// attached. `KeyWindowRouter.attach` replaces each workspace window's delegate
/// (`WindowCloseInterceptor`), and SwiftUI then no longer delivers an external event to an
/// open window: it makes a scene for the event and calls that scene's `onOpenURL` before the
/// scene's window exists (`docs/decisions/2026-12-06-windows-d2-external-event-scene.md`).
/// It is passed only through synchronous calls.
struct ExternalEventScene {
    let facade: AppState
    /// The scene's owner claim token; nil for a sibling.
    let ownerClaimToken: UUID?
}

/// File › New Window (WD3) and WD7's "otherwise a new window" (`docs/window-state-gates.md`
/// §5.2, §6.1).
///
/// SwiftUI creates the scene. The next workspace scene to appear takes the oldest waiting
/// request in `WindowFacadeHolder.init`, and the request's action runs on that scene's façade
/// once its window attaches. A request that no scene takes, or a scene whose window never
/// attaches, expires, so a lost open can never run in an unrelated window later. A scene whose
/// window attaches only after its open expired, or that appears only then, closes that window
/// while it is still empty: the requesting window already reported the open, and no blank window
/// is left behind (W8).
///
/// An external event's scene is WD7's new window (`adopt`) or, when another window takes the
/// open, closes as it attaches while still empty (`closeWhenAttached`).
@MainActor
final class WorkspaceWindowRequests {
    static let shared = WorkspaceWindowRequests()
    private static let timeout: Duration = .seconds(3)

    private struct Request {
        let id = UUID()
        /// Only a scene on this registry may take the request.
        weak var registry: AppDocumentRegistry?
        let action: ((AppState) -> Void)?
        /// Runs instead of `action` when no window opened for the request in time.
        let onExpire: (() -> Void)?
    }

    /// A sibling façade belongs to one scene. The app-owned façade is shown by every scene
    /// that claims it, so its claim token tells those scenes apart: a released claim's scene
    /// can neither run nor close anything in the next owner scene.
    private struct SceneKey: Hashable {
        let facade: ObjectIdentifier
        let ownerClaimToken: UUID?

        init(_ facade: AppState, _ ownerClaimToken: UUID?) {
            self.facade = ObjectIdentifier(facade)
            self.ownerClaimToken = ownerClaimToken
        }
    }

    private struct Claim {
        weak var facade: AppState?
        let request: Request
    }

    private struct BlankScene {
        weak var facade: AppState?
    }

    private struct LateScene {
        weak var registry: AppDocumentRegistry?
    }

    private var waiting: [Request] = []
    private var claims: [SceneKey: Claim] = [:]
    /// Scenes whose window closes as it attaches while still empty: their open expired, or
    /// their external event opened in another window.
    private var blankScenes: [SceneKey: BlankScene] = [:]
    /// Scenes that were asked for an open which expired before they appeared, as in a slow launch.
    private var lateScenes: [LateScene] = []

    private init() {}

    /// Whether a new workspace window can be opened for `registry`: some scene or command has
    /// installed SwiftUI's opener, and the scenes it opens belong to this registry. Hosted
    /// fixtures build their own registries, which no scene ever shows.
    func canOpenNewWindow(for registry: AppDocumentRegistry) -> Bool {
        WorkspaceSceneReopener.shared.sceneOpener != nil
            && WorkspaceSceneReopener.shared.knownOwner?.registry === registry
    }

    /// Opens a new workspace window on `registry`, then runs `action` on its façade when its
    /// window attaches. `opener` is SwiftUI's `openWindow` for the workspace group; without
    /// one, the opener a scene installed is used. Returns false, opening nothing, when no
    /// scene for `registry` can be opened.
    @discardableResult
    func openNewWindow(
        on registry: AppDocumentRegistry,
        opener: (() -> Void)? = nil,
        then action: ((AppState) -> Void)? = nil,
        ifItNeverOpens onExpire: (() -> Void)? = nil
    ) -> Bool {
        guard WorkspaceSceneReopener.shared.knownOwner?.registry === registry,
              let open = opener ?? WorkspaceSceneReopener.shared.sceneOpener
        else {
            return false
        }
        let request = Request(registry: registry, action: action, onExpire: onExpire)
        waiting.append(request)
        expire(request.id)
        open()
        return true
    }

    /// A new workspace scene takes the oldest waiting request for its registry. With none
    /// waiting, a sibling is the late scene of an open that expired. A scene of the app-owned
    /// façade can also be a Dock reopen, which has no request, so it is never taken for one.
    func claimNextRequest(for facade: AppState, ownerClaimToken: UUID?) {
        waiting.removeAll { $0.registry == nil }
        lateScenes.removeAll { $0.registry == nil }
        let key = SceneKey(facade, ownerClaimToken)
        if let index = waiting.firstIndex(where: { $0.registry === facade.registry }) {
            claims[key] = Claim(facade: facade, request: waiting.remove(at: index))
        } else if ownerClaimToken == nil,
                  let index = lateScenes.firstIndex(where: { $0.registry === facade.registry })
        {
            lateScenes.remove(at: index)
            blankScenes[key] = BlankScene(facade: facade)
        }
    }

    /// WD7's new window for an external open is the event's own scene: no other scene is
    /// requested, and the open has the same three-second expiry as `openNewWindow`. Returns
    /// false when the scene already holds a request (a second URL, or a New Window it took)
    /// or its window has attached; the caller then asks for a new window.
    func adopt(
        _ scene: ExternalEventScene,
        then action: @escaping (AppState) -> Void,
        ifItNeverOpens onExpire: @escaping () -> Void
    ) -> Bool {
        let key = SceneKey(scene.facade, scene.ownerClaimToken)
        guard claims[key]?.facade !== scene.facade,
              !KeyWindowRouter.shared.hasAttachedWindow(scene.facade)
        else {
            return false
        }
        blankScenes[key] = nil
        let request = Request(registry: scene.facade.registry, action: action, onExpire: onExpire)
        claims[key] = Claim(facade: scene.facade, request: request)
        expire(request.id)
        return true
    }

    /// The event's open went to another window (an empty frontmost window, WD1, a refusal), so
    /// this scene's window closes as it attaches while still empty. A scene
    /// that took a New Window or WD7 request was asked for: it keeps the request and stays.
    func closeWhenAttached(_ scene: ExternalEventScene) {
        blankScenes = blankScenes.filter { $0.value.facade != nil }
        let key = SceneKey(scene.facade, scene.ownerClaimToken)
        guard claims[key]?.facade !== scene.facade else { return }
        blankScenes[key] = BlankScene(facade: scene.facade)
        // If the unused scene never attaches, it must not reserve the owner forever.
        if let token = key.ownerClaimToken {
            expire(token)
        }
    }

    /// `facade`'s window attached. `ownerClaimToken` is its scene's claim token, nil for a
    /// sibling. A blank scene's window closes; otherwise the request the scene took runs, once.
    func noteAttached(_ facade: AppState, ownerClaimToken: UUID?) {
        let key = SceneKey(facade, ownerClaimToken)
        if let blank = blankScenes.removeValue(forKey: key), blank.facade === facade {
            closeBlankWindow(of: facade, ownerClaimToken: ownerClaimToken)
            return
        }
        guard let claim = claims[key], claim.facade === facade else { return }
        claims[key] = nil
        claim.request.action?(facade)
    }

    /// Whether `facade`'s scene took an open that runs once its window attaches. File › New
    /// Window has no action, so its window still counts as empty.
    func holdsOpen(for facade: AppState) -> Bool {
        claims.values.contains { $0.facade === facade && $0.request.action != nil }
    }

    var hasWaitingRequests: Bool {
        !waiting.isEmpty || claims.values.contains { $0.facade != nil }
    }

    #if DEBUG
        func resetForTesting() {
            waiting.removeAll()
            claims.removeAll()
            blankScenes.removeAll()
            lateScenes.removeAll()
        }

        /// Runs the three-second expiry now for every request still waiting or claimed.
        func expireAllForTesting() {
            let ids = waiting.map(\.id) + claims.values.map(\.request.id)
                + blankScenes.keys.compactMap(\.ownerClaimToken)
            for id in ids {
                expireNow(id)
            }
        }
    #endif

    private func expire(_ id: UUID) {
        Task { @MainActor in
            try? await Task.sleep(for: Self.timeout)
            self.expireNow(id)
        }
    }

    private func expireNow(_ id: UUID) {
        if let blank = blankScenes.first(where: { $0.key.ownerClaimToken == id }),
           let facade = blank.value.facade
        {
            blankScenes[blank.key] = nil
            releaseOwnerClaim(id, for: facade)
            return
        }
        // A claim whose scene went away before its window attached never ran either, so it
        // stays until its own expiry reports it.
        let claimed = claims.first { $0.value.request.id == id }
        let request = waiting.first { $0.id == id } ?? claimed?.value.request
        waiting.removeAll { $0.id == id }
        claims = claims.filter { $0.value.request.id != id }
        blankScenes = blankScenes.filter { $0.value.facade != nil }
        // File › New Window has no action: its late window is still the window that was asked
        // for. A late window for an open would be blank, so it closes when it attaches. The
        // scene's own key keeps that from closing a later scene of the app-owned façade.
        if claimed == nil, let request, request.action != nil {
            lateScenes.append(LateScene(registry: request.registry))
        } else if let claimed, let facade = claimed.value.facade, request?.action != nil {
            if let token = claimed.key.ownerClaimToken {
                releaseOwnerClaim(token, for: facade)
            } else {
                blankScenes[claimed.key] = BlankScene(facade: facade)
            }
        }
        // The open never ran: say so where it was asked for, instead of leaving it silent.
        request?.onExpire?()
    }

    private func releaseOwnerClaim(_ token: UUID, for facade: AppState) {
        let router = KeyWindowRouter.shared
        // A retired scene closes at attach, before it could use the replacement's façade.
        guard router.isCurrentOwnerClaim(token, facade: facade) else { return }
        router.releaseUnattachedClaim(facade)
    }

    /// Deferred: `noteAttached` runs while SwiftUI reports the hosting window. The window
    /// stays if something opened in it meanwhile.
    private func closeBlankWindow(of facade: AppState, ownerClaimToken: UUID?) {
        Task { @MainActor [weak facade] in
            guard let facade else { return }
            // A different scene may have reclaimed the same empty owner since attach.
            let router = KeyWindowRouter.shared
            if let ownerClaimToken, !router.isCurrentOwnerClaim(ownerClaimToken, facade: facade) { return }
            guard facade.isEmptyWorkspaceWindow else { return }
            router.closeAttachedWindow(of: facade, skippingCloseChecks: true)
        }
    }
}
