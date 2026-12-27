# New Window and the Open rule share one queue of scene requests

- Date: 2026-11-06
- Scope: Windows PR D2; WD3 and WD7 in `docs/window-state-gates.md` §5.2, §5.3, and §9.1.

File › New Window is ⇧⌘N and ⌘N stays New File (WD3). The command asks SwiftUI for a new
workspace scene through `WorkspaceWindowRequests`. The next scene on the same registry takes
the oldest waiting request in `WindowFacadeHolder.init`, and the request's action runs when
that scene's window attaches. A request that no scene takes within three seconds, or whose
scene never attaches, is dropped, so a lost open cannot run later in an unrelated window. An
open the user asked for then says so in the window that asked: "A new window for A.md did
not open." A request names its registry: a scene of another registry cannot take it. Every
scene is admitted, so this PR removes C's refused-sibling fallback (`WindowOpenAdmission`
still refuses a façade built to refuse). A sibling's untouched blank takes no ownership
record, so a sibling that goes away before its window closes leaves nothing for a reused
address.

`routeOpen` is the §5.2 "Same rule as Open". File › Open…, Open Recent, the empty state, a
preview link to a file outside the root, and New File's save panel start in the window that
received the command. Finder, the Dock, and `open -a` start in the frontmost workspace
window by AppKit z-order (`openExternalFile`). Each such event arrives in a scene SwiftUI
makes for it, which is the open's new window or closes as it attaches
(`docs/decisions/2026-12-06-windows-d2-external-event-scene.md`). WD1 runs first, across every window, this one
included. Then an empty window (no document and no root) takes the open, and any other
window asks for a new window (WD7). So Open… in a window that shows a document opens a new
window, as Typora and TextEdit do. An overlapping root is refused before a window appears,
with the Show action (§4.3). When the only overlap is this window's own root, or its own
standalone file, no new window could take the folder, so it opens here and replaces this
window's workspace, as Open… did before this PR. A file inside a root that some window has
open opens in the chosen window as that root's document: the window attaches to the shared
root context (WD2) and shows the file anchored there (W6 bullet 8b). If the open fails in
the new window, that window closes without asking `windowShouldClose` and the error appears
in the window the request came from, so no blank window is left behind. When the new
window's own WD1 check finds the file in another window (that window opened it in the
meantime), the new window closes the same way and the other window comes forward.

A request expires three seconds after it was made, and the requesting window reports it. The
open never runs there (`testANewWindowThatNeverOpensIsReportedInTheRequestingWindow`). A window
that took the request and attaches later closes while still empty. So does a scene that SwiftUI
creates only after the expiry, as in a slow launch: an expired open leaves a note, and the next
new-window scene that finds no waiting request takes the note and closes
(`testASceneThatAppearsAfterItsOpenExpiredClosesInsteadOfStayingBlank`). A scene of the
app-owned window never takes one, because a Dock reopen also makes a scene without a request.
An external event's scene is told apart: it receives the URL before its window attaches, and
keeps its file (`testAnEventSceneAfterAnExpiredOpenKeepsItsFile`).

Only the home window restores at launch: a window that New Window or a WD7 open creates
never restores (§6.1). Until E decides restoration (WD5), only the app-owned window sets
`isRestorable`, so a relaunch cannot bring the other windows back empty. New File's save
panel focuses a window that already shows the chosen file and writes nothing, because the
empty write would replace that document on disk. Otherwise the window that opens the file
empties it, after the refusals of #289 (unsaved text in a session that owns the file, a
close that is blocked). A new window that never appears, or whose close is refused, leaves
the chosen file's bytes alone.

Amended 2026-12-27: #289 found the owner of unsaved text by the exact bytes of its path, so
another spelling of the same file passed and was emptied: `A.md` for `a.md`, a file reached
through a linked folder, and any name with a composed character such as `é.md` or `が.md`,
even when the chosen URL had the file's own bytes, because `standardizedFileURL` decomposes
the name and the folder scan does not. The save panel asks before replacing a file, but it cannot know
that Plainsong holds unsaved text for it. New File now matches an unsaved document by physical
identity (a moved file) or by path alias (a file another program replaced or removed), and
checks again in the window that writes. A hard link to such a file is refused too, as WD1
treats it as the same file. Saved documents still do not block New File. The Save Copy owner
walk was not reused: it also refuses saved owners and fails for any open document without an
ownership proof, so one untitled or unreadable document would block every New File. Open,
Open Recent and preview links were left alone, because opening writes nothing.

Amended 2026-12-27 for the D2 review: a native editor can hold marked text or another pending
source publication after a document leaves the window while the model still reports it as
clean. New File treats that pending editor source as an ownership fence until the editor
publishes or abandons it, so the destination cannot be emptied during that interval.

A preview link outside the root keeps #289's readability check, now before the Open rule:
a target no window shows and that cannot be read is refused without a window appearing for
it, in a single-file window too. #292's read before a workspace is replaced does not run in
an empty window, which replaces nothing: a warm document whose disk copy cannot be read comes
back there from memory with its unsaved text. In a window that shows the file, #292's reopen
no longer closes the workspace, because WD1 does not open that file again.

Hosted fixtures build their own registries, which no scene ever shows, so their opens stay
in the window they target, as every window did before this PR. Routing tests simulate scenes
by building `WindowFacadeHolder`s and attaching their windows.

Alternatives: `WindowGroup(for:)` with a token per request (rejected for D2: SwiftUI would
persist the presented values for restoration, which is E's decision under WD5); routing an
external event to a new scene by making busy windows stop accepting it in
`handlesExternalEvents` (rejected: SwiftUI's choice between scenes is unverified on macOS 14,
and the new scene would still have to apply WD1 and close itself when the file is already
shown; SwiftUI turned out to make that scene anyway once close interception wraps the
delegate, and the 2026-12-06 decision handles it); keeping Open… in the key window (rejected: §5.2 applies the Open rule to menu Open).
