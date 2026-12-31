# Batched publication for shared-folder search refresh

- Date: 2026-12-28
- Commit: baseline parent `7edfde3f70a1f02b75c02fd5062ddbaa29aacf78`; candidate implementation is the
  unpushed commit that adds this entry
- Environment: Apple M1 Pro, 16 GB RAM, macOS 27.0, Xcode 27.0, arm64 Release evidence from the
  preceding PR #246 probe
- Fixture: the PR #246 shared-folder fixture with `Fixtures/large-1mb.md`, 200 generated notes and
  two windows. The relevant release typing budget is `< 16 ms`.
- Procedure: no new Release timing run was performed. The implementation was checked with
  `swiftc -frontend -parse`, SwiftFormat lint on changed files, `git diff --check`, and focused
  test additions. The project free-space check reported 22.52 GiB available with 13.83 GiB truly
  idle, below the 15 GiB focused-native-build threshold.
- Result: timing result pending. The existing PR #246 Release probe remains the load-bearing
  measurement and records approximately 28 ms for a key settled during the other-window refresh
  and approximately 44 ms when both searches refresh. This entry does not claim the typing gate has
  passed.

The focused implementation tests verify that edit-driven refresh still starts after the 500 ms
pause in each searching window, keeps the last completed results visible while events arrive,
publishes once at completion or failure, ignores stale events, and drops cancelled work. A Release
baseline/candidate comparison is still required before accepting the performance gate.
