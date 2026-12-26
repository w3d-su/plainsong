# Search results, dirty state, word counts and Save enablement publish only to the views that show them

Three kinds of change that happen while writing updated far more than the views that show them.
Two went through `AppState`. It re-sends what its window state, the shared registry and (until
now) the shown session publish, and every view that observes it is then evaluated again. In a
Release build that takes 20–40 ms on the main thread.

- **Search results.** A search left behind in the sidebar restarts after a typing pause while
  the Search navigator shows, and after every save with a folder open, because the folder is
  read again. Its state changes for every file searched. Only the Search navigator shows it.
- **Dirty state and word counts.** `observeCurrentDocument` forwarded everything the session
  publishes, so every save, the first key after it and most typing pauses updated the window.

The third went through `MenuBarState`, which rebuilds the menu bar when its snapshot changes:

- **Save.** It is off while the editor holds an input-method composition, so typing Zhuyin
  turned it off and on for every phrase.

Now each of them publishes on its own:

- `WorkspaceSearchStore` holds the search state. `WindowState.workspaceSearchState` still
  reads and writes it under the old name, and only `WorkspaceSearchSidebar` observes it.
- `observeCurrentDocument` forwards only the session's file URL and kind, which the title, the
  jump bar and the `hasOpenDocument` checks (toolbar, inspector, detail, menus) read through
  `AppState`. The status bar and the window's edited dot now observe the session, as the
  editor, preview and inspector already did.
- `SaveMenuState` holds `canSave` and `canSaveAs`. `MenuBarState` updates it in the same main
  run-loop pass as its snapshot, from the same key window, and `SaveMenuItems` observes it.

**A view that shows dirty state, word counts or search state must observe the session or the
store.** Reading them through `AppState` compiles, but the view then keeps an old value until
something else updates the window. The same holds for a value that nothing publishes, if one of
these changes used to refresh it. Four such cases came up here:

- The missing-file banner reads whether there are unsaved edits when Close is clicked, and
  keeps the answer for its dialog.
- The editor's image inserter works only for the file it was made for, and every save replaces
  the file. Saving an unchanged document changes nothing else that the session publishes, so
  `finishSave` publishes the session itself. Before this change an image dropped or pasted
  right after such a save disappeared without a message for about 0.3 s, until the folder
  watcher's report of the save updated the window.
- The editor gets no image inserter while a workspace item is created, renamed, moved or moved
  to the Trash. Those operations publish the shown sessions when they start and when they end.
- The editor takes text from elsewhere, such as the Inspector, when the session publishes. In a
  document with unsaved edits, an edit that keeps the word and character counts, such as a
  date's next day, publishes nothing. The source then kept the old text until something else
  updated the editor, such as the next save, a moved caret or a search restarting in the
  sidebar, and refused the first key typed before that. Now such an edit publishes the session
  when its count is ready, 0.3 s after the last one. Typing in the editor does not.

In Release builds the first key after a save takes 19 ms instead of 41 to 45 ms, and the stalls
at the start of a Zhuyin phrase and with a search left behind are gone. The cost is that in plain
typing the second and third key after a save take 3 to 4 ms longer
([measurements](../perf/2026-12-24-window-update-scope.md)). They execute the same instructions,
but no longer run right after the stall, when the CPU works faster, and now take as long as any
other key. The old build slows them as much when its autosave is postponed. Zhuyin phrases typed
after a pause do not show the cost. In a phrase typed right after a commit the third key takes 2 to
3 ms longer, on small samples, while the whole phrase is faster. Highlight trimming was reverted for
a similar effect ([2026-12-14](../perf/2026-12-14-editor-ablation.md)).

**The owner accepted that cost on 2026-12-24** to get rid of the first key's stall. This is an
exception to `project-reference.md` §12, which rejects every pull request that regresses typing
latency, whatever it adds. It covers the measured cost only: 3 to 4 ms on the second and third
key after a save, in plain typing. **On 2026-12-26 the owner also accepted** the 2 to 3 ms on the
third key of a Zhuyin phrase typed right after a commit, which this note had first denied.

Every edit while the Find bar is open, even with an empty query, and the pause after a
heading or MDX component name changes can still update the whole window. Behind a closed
bar, #417 [stopped those Find updates](../editor-find-gates.md). After a save, the folder
read now [publishes the file tree separately](2026-12-24-publish-the-file-tree-on-its-own.md).
A change in image insertion authority also updates the affected editor.

Alternatives: moving `AppState` to the Observation framework, which tracks each property a
view reads (deferred: every view, container hook and publisher test changes, for the same
effect on these three); splitting `AppState` into one object per pane (deferred for the same
reason); delaying or coalescing the forwarded publishes (rejected: the update still runs, only
on a later key); keeping the session forwarding and fixing only search and Save (rejected: the
first key after every autosave is the stall people meet most).

Supersedes: two sentences in [the state partition decision](2026-10-27-windows-b1-state-partition.md):
that `observeCurrentDocument` forwards the session's publishes straight to `AppState`, and, for
workspace search state, that a moved `@Published` property still publishes `AppState` once.
