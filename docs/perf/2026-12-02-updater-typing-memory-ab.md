# Typing latency and host RSS with the Sparkle updater running (U-G8)

- Date: 2026-12-02
- Commit: `main` at `b385eddc`, built twice in a scratch worktree. Arm A:
  `PLAINSONG_UPDATES_ENABLED=NO` (no updater). Arm B: `PLAINSONG_UPDATES_ENABLED=YES` with
  Sparkle running. The worktree's `project.yml` changed three values: the bundle
  identifier to `app.plainsong.editor.updategate-perf`, `SUFeedURL` to a loopback HTTPS
  test feed (`https://localhost:8443/appcast.xml`), and `SUPublicEDKey` to a throwaway
  key. Both arms were built with `CURRENT_PROJECT_VERSION=99999`. The commands are below.
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro, screen
  unlocked, Debug hosted test products (the configuration `make test-hosted` uses).
  Five-minute load average 4.3–5.5 for every run.
- Fixture: `Fixtures/large-1mb.md` for the markdown and MDX typing scenarios of
  `PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget`;
  `Fixtures/perf-500kb.md` (8 warm sessions) and `Fixtures/perf-100kb.md` (2 live web
  views) for `testZZZMemoryWithEightWarmSessionsAndTwoLiveWebViewsStaysUnderBudget`.
  Budgets ([release performance gates](../release-performance.md)): typing < 16 ms; app
  host RSS < 400 MB.
- Procedure: `build-for-testing` once per arm, then 20 interleaved pairs of
  `xcodebuild test-without-building` running the two tests (AB on odd pairs, BA on even
  pairs). One discarded B warm-up run came first; it creates the container the two arms
  share. Pairs 1–8 and 9–20 ran as two invocations, one after the other. Before every
  run the container defaults were seeded so that B's Sparkle starts its scheduled check
  at launch; A has no updater, so they are inert there. A typing value is one run's
  maximum over its iterations (its `M5 PERF typing <scenario> max <ms> ms` line), and the
  table gives the median and maximum of the 20 per-run values. The exact commands are
  under "Commands".
- Result: both budget tests passed in all 40 runs (80 test cases; every run exited 0).
  Host RSS is 2.6 MB higher with the updater (paired median, higher in 19 of 20 pairs;
  arm medians 156.05 vs 153.45 MB), 39% of the 400 MB budget. That is a fixed cost, not
  "unchanged"; whether U-G8 accepts it is the owner's decision
  (`docs/auto-update-plan.md` §5). EditorKit's typing hot path is unchanged within noise,
  every scenario under 0.4 ms against the 16 ms budget, but that does not close U-G8's
  typing half; see "What the typing number does not show".

The updater was live in every B run and in no A run. Each B run made exactly one
`GET /appcast.xml` to the test feed, at launch, in the second the tests started (for
example, pair 1: host up at 01:58:34.4, feed request at 01:58:34, tests
01:58:34.96–36.27). The server logs whole seconds, so the request came before the tests
or within their first 40 ms. No A run made a request. The feed served build 9107, so B
found no update and installed nothing.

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

Both arms link and load the Sparkle framework; only B creates and starts the updater. So
the RSS difference comes from starting the updater, not from linking Sparkle, and it
shows in every pair but one (pair 16).

## What the typing number does not show

The typing test is EditorKit only. `EditorPerformanceProbe.measureTypingHotPath` times
`EditingBehaviorsSupport.handleProposedChange` in a tight loop on an `STTextView` that is
in no window, with no run-loop turn. For the plain and newline scenarios it does not
insert the text; the handler only lets native input through. The loop ran in the hosted
process with the updater started in B, but it exercises no `AppState`, SwiftUI or window
update and no display. Sparkle's timers and callbacks could not run between its
keystrokes, and the feed check came at launch rather than during typing. So the result
shows that a started updater does not slow the isolated editor hot path. It does not show
that typing in the app is unchanged while the updater works, which U-G8 asks. The
app-backed typing test (`AppBackedEditorPerformanceTests`) was not run. The
Release-configuration re-measurement of the release performance gates is a separate
1.0 item (`docs/release-1.0-scope.md` §5).

The run predates #328. At `b385eddc` the updater started from `PlainsongApp.init`; on
`main` it starts only after the first workspace window attaches
(`docs/auto-update-plan.md` §3.1). A re-run on `main` has to show from the feed log that
every B run still started the updater.

## Commands

`$S` is a scratch directory, `$KEY` the throwaway public key, `$ARM` `A` or `B` and
`$EN` `NO` or `YES` to match. The products, logs and scratch worktree were deleted after
the run.

```sh
git worktree add --detach "$S/perf-wt" b385eddc
# project.yml, one occurrence each:
#   PRODUCT_BUNDLE_IDENTIFIER: app.plainsong.editor -> app.plainsong.editor.updategate-perf
#   SUFeedURL: "https://w3d-su.github.io/plainsong/appcast.xml" -> "https://localhost:8443/appcast.xml"
#   SUPublicEDKey: "<the shipped key>" -> "$KEY"
cd "$S/perf-wt" && Scripts/generate-project.sh

# Once per arm.
xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug \
  -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$S/dd-perf" \
  -destination "platform=macOS,arch=$(uname -m)" \
  PLAINSONG_UPDATES_ENABLED=$EN CURRENT_PROJECT_VERSION=99999 build-for-testing
ditto "$S/dd-perf/Build/Products" "$S/perf-$ARM"

# Before every run, once the container exists.
PL="$HOME/Library/Containers/app.plainsong.editor.updategate-perf/Data/Library/Preferences/app.plainsong.editor.updategate-perf.plist"
defaults write "$PL" SUEnableAutomaticChecks -bool YES
defaults write "$PL" SUHasLaunchedBefore -bool YES
defaults write "$PL" SUAutomaticallyUpdate -bool NO
defaults write "$PL" SULastCheckTime -date "2026-11-01 00:00:00 +0000"

# One run.
xcodebuild test-without-building -xctestrun "$S/perf-$ARM"/*.xctestrun \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$S/dd-perfrun" \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testZZZMemoryWithEightWarmSessionsAndTwoLiveWebViewsStaysUnderBudget \
  > "$LOG" 2>&1
```

The feed was the U-G4–U-G7 loopback server (`docs/auto-update-plan.md` §5): Python's
`http.server` behind an `ssl` context on port 8443, bound to `127.0.0.1` and `::1`,
logging one line per request with a whole-second time, and serving the one-item 9107
feed. Each run's values come from its log: `M5 PERF typing <scenario> max <ms> ms`,
`M5 PERF memory 8 warm sessions + 2 live webviews RSS <MB> MB host` and
`M5 PERF memory 8 warm sessions + 1 webview RSS <MB> MB`. The feed request count is the
number of `GET /appcast.xml` lines the server log gained during the run.

Not recorded: the two-web-view line also logs the OS-managed WebKit helpers' RSS
(`diagnostic WebKit helpers <MB> MB (<count>)`), which the release performance gates ask
to record separately as diagnostic data. Only the host value was copied, and the logs
are gone, so this run has no helper figure. The next run should record it.
