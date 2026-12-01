# Typing latency and host RSS with the Sparkle updater running (U-G8)

- Date: 2026-12-02
- Commit: `main` at `b385eddc`, built twice. Arm A: `PLAINSONG_UPDATES_ENABLED=NO`
  (no updater). Arm B: `PLAINSONG_UPDATES_ENABLED=YES` with Sparkle running. Both arms set
  `CURRENT_PROJECT_VERSION=99999` and use the test bundle identifier
  `app.plainsong.editor.updategate-perf`. Their `SUFeedURL` is a loopback HTTPS test feed
  (`https://localhost:8443/appcast.xml`), and their `SUPublicEDKey` is a throwaway key.
  These four values were edited in a scratch worktree only.
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro, screen
  unlocked, Debug hosted test products (the configuration `make test-hosted` uses).
  Five-minute load average 4.3–5.5 for every run.
- Fixture: `Fixtures/large-1mb.md` for the markdown and MDX typing scenarios of
  `PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget`;
  `Fixtures/perf-500kb.md` (8 warm sessions) and `Fixtures/perf-100kb.md` (2 live web
  views) for `testZZZMemoryWithEightWarmSessionsAndTwoLiveWebViewsStaysUnderBudget`.
  Budgets: agent.md §12 typing < 16 ms; app host RSS < 400 MB.
- Procedure: `build-for-testing` once per arm, then 20 interleaved pairs of
  `xcodebuild test-without-building -xctestrun … -only-testing:` the two tests (AB on
  odd pairs, BA on even pairs), after one discarded warm-up run. Before every B run, the
  container defaults set `SUEnableAutomaticChecks=YES`, `SUHasLaunchedBefore=YES`,
  `SUAutomaticallyUpdate=NO` and an old `SULastCheckTime`, so Sparkle starts its scheduled
  check at launch.
- Result: pass. Typing is unchanged within noise, and every scenario is under 0.4 ms
  against the 16 ms budget. Host RSS is 2.6 MB higher with the updater (paired median;
  arm medians 156.05 vs 153.45 MB), which is 39% of the 400 MB budget. All 80 test cases
  passed, and every run exited 0.

The updater was live in every B run and in no A run. Each B run made exactly one
`GET /appcast.xml` to the test feed, at launch, in the second the tests started (for
example, pair 1: host up at 01:58:34.4, feed request at 01:58:34, tests
01:58:34.96–36.27). The server logs whole seconds, so the request came before the tests
or within their first 40 ms. The typing samples therefore show the editor with Sparkle
loaded and its check made, not typing throughout a check. No A run made a request. The
feed served build 9107, so B found no update and installed nothing.

| Measure | A median (max) | B median (max) | Paired B−A median |
|---|---|---|---|
| typing markdown plain, ms | 0.009 (0.027) | 0.006 (0.028) | −0.001 |
| typing markdown newline, ms | 0.050 (0.113) | 0.049 (0.109) | +0.002 |
| typing markdown pair, ms | 0.235 (0.355) | 0.246 (0.357) | +0.013 |
| typing mdx plain, ms | 0.001 (0.042) | 0.001 (0.002) | +0.000 |
| typing mdx jsx trigger, ms | 0.190 (0.384) | 0.195 (0.398) | −0.003 |
| host RSS, 8 warm sessions + 2 live web views, MB | 153.45 (154.6) | 156.05 (157.0) | +2.6 |
| host RSS, 8 warm sessions + 1 web view, MB | 152.6 (154.0) | 155.6 (156.3) | +2.8 |

Raw host RSS (8 warm sessions + 2 live web views), MB, pairs 1–20:

- A: 154.4, 153.8, 153.5, 154.3, 152.8, 153.9, 153.0, 152.6, 154.2, 153.9, 153.9, 153.3,
  153.0, 154.0, 153.0, 152.9, 154.6, 152.7, 153.3, 153.4
- B: 155.4, 155.8, 156.1, 156.2, 155.6, 156.5, 155.8, 156.1, 156.5, 155.6, 156.6, 155.6,
  156.5, 155.4, 155.7, 147.7, 156.0, 157.0, 156.4, 156.3

The RSS difference is the Sparkle framework and its updater objects loaded in the host,
and it shows in every pair but one (pair 16). The typing test is EditorKit only:
`EditorPerformanceProbe.measureTypingHotPath` times
`EditingBehaviorsSupport.handleProposedChange` in a tight loop on an `STTextView` that
is in no window, with no run-loop turn, and for the plain and newline scenarios it does
not insert the text (the handler only lets native input through). It ran in the hosted
process with Sparkle loaded there, but it exercises no `AppState`, SwiftUI or window
update. The app-backed typing test (`AppBackedEditorPerformanceTests`) was not run. It
does not measure display latency, and the Release-configuration re-measurement of §12 is
a separate 1.0 item (`docs/release-1.0-scope.md` §5). The products, logs and scratch
worktree were deleted after the run.
