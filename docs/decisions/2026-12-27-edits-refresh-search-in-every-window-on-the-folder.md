# An edit refreshes the search in every window on the folder

- Date: 2026-12-27
- Scope: Windows PR D2 (#246), two windows on one folder; follows
  [the typing-pause rule](2026-10-22-edit-driven-search-refresh-waits-for-a-pause.md).

Workspace search reads the unsaved text of every window, but an edit restarted only the search
of the window it was made in, and nothing at all when that window had no query. The other
window kept listing a match that was gone, or missed a new one, until the next save made the
app read the folder again: about a second with the default autosave, up to 30 seconds with the
longest one. Two cases never caught up by themselves. An unresolved change on disk stops
autosave, and Reload discards unsaved text without writing anything.

Now `restartActiveWorkspaceSearchAfterRelevantEdit` schedules the existing delayed refresh in
every window on the folder that has a query, whichever window has the edit. Each window keeps
its own 500 ms pause, and a window that shows Files waits until Search shows. A key only
replaces a waiting task in each of those windows. It publishes nothing there and does nothing
for a window without a query, so the [shared-root rule](2026-10-30-windows-shared-root-lifecycle.md)
against fanning body edits out still holds. Reload restarts the search at once in the same windows.

The cost is one more folder search per typing pause for every other window that is searching. A
key that lands on that refresh, about half a second after the last one, can take about 34 ms instead
of 11 ms, as it already does with a search in its own window. Continuous typing does not change
([measurements](../perf/2026-12-27-shared-folder-search-typing.md)). The owner has not accepted that
cost yet.

Alternatives: leave it to the next save (rejected: it never comes in the two cases above, and
`docs/window-state-gates.md` §2.3 asks for each affected window's refresh); restart the other
windows' searches on every edit (rejected: it clears their results and publishes per key, which
the typing-pause rule removed); one shared search per folder (rejected: each window has its own
query, limits and results).
