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
- Fixture: `Fixtures/large-1mb.md` and the MDX typing scenarios of
  `testTypingLatencyStaysUnderFrameBudget`, plus
  `testZZZMemoryWithEightWarmSessionsAndTwoLiveWebViewsStaysUnderBudget`. Budgets:
  agent.md §12 typing < 16 ms; app host RSS < 400 MB.
- Procedure: `build-for-testing` once per arm, then 20 interleaved pairs of
  `xcodebuild test-without-building -xctestrun … -only-testing:` the two tests (ABAB…
  alternating to BA on even pairs), after one discarded warm-up run. Before every B run, the
  container defaults set `SUEnableAutomaticChecks=YES`, `SUHasLaunchedBefore=YES`,
  `SUAutomaticallyUpdate=NO` and an old `SULastCheckTime`, so Sparkle starts its scheduled
  check at launch.
- Result: pass. Typing is unchanged within noise, and every scenario is under 0.4 ms
  against the 16 ms budget. Host RSS is 2.6 MB higher with the updater (156.1 vs 153.4 MB
  median), which is 39% of the 400 MB budget. All 80 test cases passed, and every run exited 0.

The updater was live in every B run and in no A run. Each B run made exactly one
`GET /appcast.xml` to the test feed, in the same second as the test host launched and
the tests started (for example, pair 1: host up at 01:58:34.4, feed request at 01:58:34,
tests 01:58:34.96–36.27). No A run made a request. The feed served build 9107, so B found
no update and installed nothing.

| Measure | A median (max) | B median (max) | Paired B−A median |
|---|---|---|---|
| typing markdown plain, ms | 0.009 (0.027) | 0.006 (0.028) | −0.001 |
| typing markdown newline, ms | 0.050 (0.113) | 0.049 (0.109) | +0.002 |
| typing markdown pair, ms | 0.235 (0.355) | 0.246 (0.357) | +0.013 |
| typing mdx plain, ms | 0.001 (0.042) | 0.001 (0.002) | +0.000 |
| typing mdx jsx trigger, ms | 0.190 (0.384) | 0.195 (0.398) | −0.003 |
| host RSS, 8 warm sessions + 2 live web views, MB | 153.4 (154.6) | 156.1 (157.0) | +2.6 |
| host RSS, 8 warm sessions + 1 web view, MB | 152.6 (154.0) | 155.6 (156.3) | +2.8 |

Raw host RSS (8 warm sessions + 2 live web views), MB, pairs 1–20:

- A: 154.4, 153.8, 153.5, 154.3, 152.8, 153.9, 153.0, 152.6, 154.2, 153.9, 153.9, 153.3,
  153.0, 154.0, 153.0, 152.9, 154.6, 152.7, 153.3, 153.4
- B: 155.4, 155.8, 156.1, 156.2, 155.6, 156.5, 155.8, 156.1, 156.5, 155.6, 156.6, 155.6,
  156.5, 155.4, 155.7, 147.7, 156.0, 157.0, 156.4, 156.3

The RSS difference is the Sparkle framework and its updater objects loaded in the host,
and it shows in every pair but one. The typing test times the editor's keystroke handling
in the hosted process. It does not measure display latency, and the Release-configuration
re-measurement of §12 is a separate 1.0 item (`docs/release-1.0-scope.md` §5). The
products, logs and scratch worktree were deleted after the run.
