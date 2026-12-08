# Hosted typing with the editor's proposed-size sizing, interleaved against main

- Date: 2026-12-07
- Commit: base `c7190300` (main); candidate is the commit that adds this file (PR #362's review
  fixes on `0c05a937`), which makes `MarkdownTextView` return its proposed size
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro, 16 GB, Debug, hosted
- Fixture: `Fixtures/large-1mb.md`; the 16 ms typing budget in the
  [release performance gates](../release-performance.md)
- Procedure: each arm built with `build-for-testing` into its own DerivedData, then six
  rounds of `xcodebuild test-without-building -only-testing:` for
  `AppBackedEditorPerformanceTests/testHostedCustomSelectionThemeTypingStaysUnderFrameBudget` and
  `testHostedGlassThemeTypingStaysUnderFrameBudget`, alternating which arm runs first
  (base, branch / branch, base / …); 1-minute load average recorded before each run
- Result: no measurable difference; the only over-budget sample was on main

| Workload | Samples per arm | main median | Candidate median | main max | Candidate max | Over 16 ms (main / candidate) |
|---|---|---|---|---|---|---|
| Standard theme, ordinary insertion | 60 | 4.897 ms | 5.352 ms | 7.183 ms | 14.288 ms | 0 / 0 |
| Glacier Glass, ordinary insertion | 60 | 5.418 ms | 5.183 ms | 8.031 ms | 9.227 ms | 0 / 0 |
| Custom selection theme, ordinary insertion | 6 | 9.809 ms | 8.988 ms | 16.816 ms | 12.854 ms | 1 / 0 |

Load average ranged from 31 to 67 during the runs and rose through them, so medians moved in
both directions between arms. A single earlier candidate run at load 48–75 put the custom
selection sample at 19.944 ms; main's 16.816 ms sample at load 61 shows the same test exceeding
the budget without the change. The sizing override returns the proposal without reading text or
layout, and is only reached on a SwiftUI layout pass.

Custom selection samples (ms), round 1–6, main: 15.917, 7.015, 9.867, 9.752, 9.680, 16.816;
candidate: 7.302, 10.470, 7.505, 6.383, 12.854, 12.738.

This is a Debug, hosted measurement on a loaded machine, not the Release keystroke-to-screen
gate.
