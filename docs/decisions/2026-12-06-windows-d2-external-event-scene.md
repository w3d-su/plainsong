# An external open's own scene is its new window, or it closes

- Date: 2026-12-06
- Scope: Windows PR D2; WD7 and W8 bullet 1 in `docs/window-state-gates.md` §5.2 and §11.

The W8 bullet 1 owner smoke on `15000173` (2026-12-05) failed every Finder, Dock and
`open -a` row. An open into an empty frontmost window also left a blank window. An open beside
a document opened a blank window and not the file. An open of a file another window showed
did not bring that window forward. An open of a file inside an open root left only a blank
window. The cause is in SwiftUI, not in the Open rule.

`KeyWindowRouter.attach` replaces each workspace window's delegate with
`WindowCloseInterceptor`, a forwarding object, so that WD8 can refuse a close on every path.
On macOS 27.0 (26A428), four probe apps showed what that does to external events:

- A. One unwrapped `WindowGroup` window whose view prefers `"*"`: `open -a` with a file
  reaches that window's `onOpenURL`, and no scene is made.
- B. The same with `application(_:open:)` in the app delegate: both it and `onOpenURL` run,
  so the delegate cannot take the event away from SwiftUI.
- C. Two unwrapped windows: the event reaches the frontmost one.
- D. Each window's delegate wrapped by a forwarding `NSObject`: every event makes a new
  scene, and that scene's `onOpenURL` runs before its window exists.

A Debug build of `984535f7` with temporary logging matched D. For every `open -a`, the
holder of a new scene was built, its `onOpenURL` ran about 180 ms later, and its window
attached about 250 ms after that. `main` wraps delegates the same way. There C's fallback
refused the extra scene and closed it as it attached, which is why the W0 smoke on `main`
passed. D2 admits every scene, so the extra scene stayed, blank and frontmost, and the next
event treated it as the empty frontmost target.

Decision: when `onOpenURL` reaches an admitted scene whose window has not attached and whose
owner claim is current, that scene is the event's scene (`WindowFacadeHolder.openExternalURL`,
`ExternalEventScene`). Routing is unchanged: the frontmost attached workspace window by
z-order, with the home window as fallback, applies WD1 and then WD7.

- If WD7 needs a new window, the event's scene is that window (`WorkspaceWindowRequests.adopt`).
  The open is the scene's request. It runs when the window attaches, has the usual three-second
  expiry, and reports a failure in the frontmost window it started from. No other scene is
  requested.
- If the open lands anywhere else (an empty frontmost window, WD1 focus, a refusal), the scene
  is marked. Its window closes as it attaches while it is still empty, without asking
  `windowShouldClose`. A sibling mark has no deadline. An unattached owner scene releases
  its claim after three seconds, as an expired WD7 open does; a late window closes as a
  retired scene. Neither timeout may release a newer claim. (`closeWhenAttached`)
- If the event's scene is the only workspace window (launch, or every window closed), it takes
  the open itself.
- A scene that already took a New Window or WD7 request keeps it. It is neither adopted nor
  closed, and the event asks for a window of its own.
- A URL that reaches an attached window, a refused façade, or a retired owner scene takes the
  frontmost-window path as before. A retired owner scene's window closes in `attach` before
  any request could run there.

Claims and marks in `WorkspaceWindowRequests` are keyed by façade and owner claim token.
`attach` resolves a missing token to the current claim. The app-owned façade is shown by every
scene that claims it, so a façade-only key let one owner scene's expired open or mark close the
next owner scene, such as a Dock reopen, once the first claim had been released
(`WindowLateSceneAppTests/testAnExpiredOpenOnTheOwnerDoesNotCloseALaterOwnerScene`). Before this
change, an expired open on the owner could already do that.

Known limits:

- Only macOS 27.0 was probed. An OS that calls `onOpenURL` after the scene's window attached
  takes the frontmost-window path. That keeps WD7 for the empty and busy cases, but WD1 or a
  refusal then leaves that window empty. The macOS 14 VM smoke W9 needs should record the order.
- An unused event window can appear for a moment before it closes, as C's refused sibling did.
  In the common case, a frontmost window that shows a document, the event's window is the
  result and nothing flashes.
- If ⇧⌘N and a Finder open land within one scene-creation gap and SwiftUI builds the event's
  scene first, one extra empty window can remain. No request is lost.
- Each scene's `onAppear` installs its `openWindow` as the reopener's opener, an unused event
  scene's included, as C's refused siblings already did. Menu commands install their own first.

Alternatives:

- Implement `application(_:open:)` to take events from SwiftUI. Rejected: probe B shows that
  SwiftUI still handles the event.
- Stop wrapping the delegate, or intercept closes some other way. Rejected: WD8 needs
  `windowShouldClose` on every close path (close button, ⌘W, Close All, AppleScript,
  `performClose`). `windowDismissBehavior` is macOS 15+ and cannot refuse per attempt, and
  private-class swizzles fail silently.
- Take over the `kAEOpenDocuments` Apple Event handler. Not probed for sandbox file grants,
  SwiftUI re-registering its handler, cold launch, or Dock folder drops. A possible follow-up
  with its own probe.
- Always close the event's scene and keep WD7's second `openWindow`. Rejected: an open beside
  a document would show two windows, one of them closing. It also relies on an opener that
  usually comes from an event scene that has already closed. With the owner's window closed
  beside a busy sibling, it puts the file in a non-restorable sibling.
- Hand a New Window request over to the event's scene. Rejected: if SwiftUI delivers the event
  to the scene `openWindow` is building, the hand-off loses the user's New Window.
- Mark `WindowOpenAdmission` false on the event's façade, as C did. Rejected: it would refuse
  the long-lived app-owned façade when the event's scene claimed it. It also skips the
  still-empty check and cannot make the scene WD7's new window.
