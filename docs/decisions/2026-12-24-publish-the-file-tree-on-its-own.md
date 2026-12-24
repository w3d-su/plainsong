# The file tree publishes only to the views that show it

With a folder open, every save makes the folder watcher read the folder again, about 0.3 s
later. The new file tree was stored in `WindowState`, which `AppState` re-sends, so the whole
window was updated after every autosave, although nothing on screen had changed. A key typed at
that moment waited for the update.

Comparing the old and the new tree does not help. A save replaces the file, the row IDs contain
the file's inode, and so the saved file really gets a new row every time.

Now `WorkspaceTreeStore` holds the tree and publishes on its own. `WindowState.workspaceTree`
still reads and writes it under the old name. `WorkspaceFilesSidebar` observes the store.
Everything else reads the tree when it needs it, such as when a jump bar menu opens.

**A view that shows the tree must observe the store, and so must a view that shows a value which
only the tree's update used to refresh.** Two such cases came up:

- **The Search navigator.** Search is not ready while the folder is being read, and nothing
  publishes when it is ready again. The navigator would have stayed on "Preparing workspace…"
  after a save. It now checks again when the store publishes. The tree is therefore stored last,
  after everything that decides whether search is ready.
- **The editor's image inserter.** It works only for the file it was made for. When that file is
  replaced, the session now publishes itself, so that the editor asks for a new inserter. After
  saving an unchanged document, only the window's update did that.

A folder read still updates the window once, when it starts: it resets the workspace search,
whose state `WindowState` publishes. That one stays here on purpose. While an item is moved to the
Trash, the same update tells the editor to refuse images, and nothing else does.
[PR #413](https://github.com/w3d-su/plainsong/pull/413) moves the search state out of the window
and tells the editor itself. With both changes, a folder read that finds no new, renamed, removed
or replaced file updates only the navigators.

The [measurement](../perf/2026-12-24-file-tree-updates.md) found the stall gone for a key typed
just as the folder read ends, and a cost: after a pause of 1.3 to 2 s the third key takes 0.7 to
2.2 ms longer, and the second up to 0.4 ms.

Alternatives: comparing the trees without the saved file's ID (rejected: the sidebar's rows
would keep IDs that no longer name a file); not reading the folder after the app's own save
(rejected: the scan, the search and the image thumbnails need the new file, and another program
may have changed something in the same 0.3 s); keeping the row ID across a save (deferred: the
ID also proves which file a rename, a move or the Trash acts on).

Supersedes, for the file tree, one sentence in
[the state partition decision](2026-10-27-windows-b1-state-partition.md): that a moved
`@Published` property still publishes `AppState` once.
