# An edit refreshes the active workspace search only after a typing pause, and only while Search shows

With a query active, every edit to a workspace document called `startWorkspaceSearch`.
Each call cancelled the running search, replaced `workspaceSearchState` with empty results
(a whole-window `AppState` publish and a flash of "Waiting…" per keystroke) and, 200 ms
after the last edit, re-read every candidate file, re-read the ignore files and hashed every
searched file. It did this even while the Files navigator was showing, because switching to
Files keeps the query.

Now `restartActiveWorkspaceSearchAfterRelevantEdit` schedules
`WorkspaceSearchEditRefresh`: the restart runs once edits have paused for 500 ms, so typing
touches no search state. While the Files navigator shows, the edit only marks the search
for a refresh, which runs when Search shows again (`selectWorkspaceSidebarMode`,
`focusWorkspaceSearch`). Any search start (a new query, a reload refresh) cancels a waiting
edit refresh. The refresh uses fresh dirty overlays and stages its events off the published state,
so the last completed results remain visible until one completed or failed terminal state is ready.
See [the batching decision](2026-12-28-batch-edit-driven-workspace-search-refresh.md).

In the same lane: `applyWorkspaceSearchFileResult` places each result by binary search in
the path-sorted array instead of a linear lookup plus a full re-sort per event, which was
quadratic over a large result set. The search pipeline computes a file's SHA-256 content
fingerprint only when the file emits a result, instead of for every searched file.

Alternatives: keep the previous results visible and re-match only the edited session's
overlay (deferred: the pipeline's overlay, fingerprint and navigation contracts would all
change, and the pause already removes the per-keystroke cost); restart immediately but skip
the state reset (rejected: the old search would keep emitting results for the pre-edit text);
pause only on a collapsed sidebar (rejected: switching to Files is the common way to leave a
query behind); publish every replacement event while retaining the old results (rejected: the
Release path still pays the per-event publication cost).
