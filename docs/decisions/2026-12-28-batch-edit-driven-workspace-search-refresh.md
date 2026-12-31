# Batch edit-driven workspace search refresh publication

- Date: 2026-12-28
- Scope: Windows PR D2 (#246), replacement searches started after the 500 ms edit pause
- Related evidence: [shared-folder search typing](../perf/2026-12-27-shared-folder-search-typing.md)

## Decision

An edit-driven refresh keeps the last completed search visible while the replacement search is
running. Its `WorkspaceSearchRefreshBuffer` receives file, skipped-file and progress events from a
utility worker without publishing `WorkspaceSearchStore` or sorting results on the main actor. A
completed event replaces the visible state once. A failure publishes one terminal failure state
while retaining the previous results. A cancelled task discards the buffer and leaves the visible
state unchanged.

The refresh is still scheduled independently in every searching window after that window's 500 ms
typing pause. Each window keeps its own query, limits and result state. The buffer changes only
publication timing and intermediate presentation, so it does not remove or combine any window's
refresh request.

## Why

The Release probe for PR #246 showed that another window's search refresh can make the key landing
on the refresh settle at about 28 ms, and searches in both windows can settle at about 44 ms. The
existing refresh made this more visible by clearing the old results at the beginning and publishing
for every result and progress event. Those publications caused the sidebar to re-render while the
search was still assembling its replacement state.

Keeping the old state visible avoids an empty-results transition during the refresh. Staging the
events avoids per-event store notifications and leaves one final state transition for the sidebar.
The search pipeline, its dirty overlays, generation checks and task cancellation remain unchanged.

## Alternatives considered

- Refresh only the edited window. Rejected because every searching window on the folder must see
  the edit after its own pause.
- Share one search result per folder. Rejected because windows have independent queries, limits and
  result selection.
- Skip the refresh when another window is active. Rejected because the stale-result case remains.
- Publish every event while retaining the old results. Rejected because it leaves the main-thread
  publication cost in the Release path.
- Re-match only the edited overlay. Deferred because it would change the search pipeline's overlay,
  fingerprint and navigation contracts.

The event accumulator is deliberately limited to edit-driven replacements. Ordinary searches keep
their existing incremental publication behavior. Cancellation still cancels the consumer and
drops the uncommitted buffer, while the terminal commit rechecks the task token and search context
before touching the published state.

## Verification status

The focused tests cover stale events, cancellation, terminal failure, completed replacement, old
results remaining visible during intermediate events and the absence of per-event
`objectWillChange`. Release timing and full native CI remain open because this worktree was below
the project's focused-build free-space threshold when the implementation was made.
