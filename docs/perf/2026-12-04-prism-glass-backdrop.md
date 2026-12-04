# Prism Glass backdrop: window-server cost and typing latency

- Date: 2026-12-04, Asia/Taipei; window-server samples 04:42-04:52, typing runs 05:04.
- Commit: the working tree of `phase3-prism-glass-theme` over `f917ff5d`, as committed with
  this file.
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), arm64, Debug.
  1-minute load 3.3-5.8 (the owner's normal background load) except where noted.
- Fixture: `Fixtures/kitchen-sink.md` in a 1280 × 800 pt two-pane window (light
  appearance) for the window server; `Fixtures/large-1mb.md` for typing, against the
  agent.md §12 keystroke budget of 16 ms.
- Procedure: below.
- Result: **pass**. While the light moves at 10 fps, the app process stays at 0-0.4% CPU and
  WindowServer takes about 2 points of one core more than with the standard theme. Typing
  on 1 MiB over the moving light stays under the 16 ms budget (at most 7.3 ms), in the same
  range as the standard theme in the same runs.

## Window server

A Debug build re-signed as `app.plainsong.uicheck` ran in front, launched with
`PLAINSONG_DEBUG_WORKSPACE_SEARCH_FIXTURE=ws4a-visual`, with the theme switched from the
View menu between samples. Each sample is the second report of
`top -l 2 -s 20 -pid <app> -pid <WindowServer> -stats pid,cpu` (a 20 s average; the first
Prism Glass sample used `-s 30`). The light was moving: two window captures 16 s apart
differ by a mean of 2.8/255 over an empty glass region, against 0.4/255 (JPEG noise) for an
inactive app, whose light holds still.

| Order | Editor theme | WindowServer % | App % |
|---|---|---:|---:|
| 1 | Prism Glass (30 s) | 50.2 | 0.4 |
| 2 | Plainsong | 45.7, 46.1 | 0.0, 0.0 |
| 3 | Prism Glass | 47.4, 48.5 | 0.0, 0.0 |
| 4 | Plainsong | 47.3, 46.8 | 0.3, 0.0 |
| 5 | Prism Glass | 48.5, 48.0 | 0.0, 0.0 |

Mean of the 20 s samples: Plainsong 46.5, Prism Glass 48.1 (+1.6 points); with the 30 s
sample, 48.5 (+2.0). WindowServer's own level swings with everything else on screen, so
treat the difference as approximate. One earlier pair, at the first 24 fps setting and with
a hosted test build running, read 38.3 against 19.7; that motivated the drop to 10 fps (the
light moves a few points a second, so a frame every tenth of a second steps it by less than
a pixel) but is too noisy to compare with the table.

The app's own share is the result that bears on typing: the animations are committed once
and interpolated by the window server, so the main thread does nothing per frame.

## Typing

`PerformanceTests/AppBackedEditorPerformanceTests/testHostedPrismGlassThemeTypingStaysUnderFrameBudget`
mounts the 1 MiB fixture in the hosted editor twice per theme, alternating the order
(standard, glass, glass, standard), and times five ordinary insertions in each with the
same `measureHostedUpdate` the other hosted typing gates use. The Prism Glass fixtures put
the editor, with its clear background, over `ThemeBackdropBackground` and set the
backdrop's `keepsMovingForTesting`: the test host is never the active app, so its window's
occlusion and activation notifications would otherwise hold the light still. The test
checks that the light is still moving after the timed insertions.

Ten insertions per theme per run, in ms. Both runs began right after a hosted build, at a
1-minute load of 13.3 and 18.1.

| Run | Theme | Samples | Mean | Max |
|---|---|---|---:|---:|
| 1 | Plainsong | 10.041 3.713 3.065 4.404 3.057 5.865 3.595 3.517 4.738 4.598 | 4.66 | 10.04 |
| 1 | Prism Glass | 4.239 4.533 3.718 4.446 3.444 7.252 3.921 3.698 4.660 3.330 | 4.32 | 7.25 |
| 2 | Plainsong | 4.832 5.514 4.878 3.005 5.371 5.848 3.142 4.764 3.043 4.376 | 4.48 | 5.85 |
| 2 | Prism Glass | 4.107 5.591 5.053 3.930 5.112 6.204 3.644 5.275 3.795 5.113 | 4.78 | 6.20 |

Every sample is under the 16 ms budget, and the two themes overlap within each run.

An earlier version of the test un-paused the light once before typing and checked it only
then. The check after the insertions, added in review, found that the window's occlusion or
activation notifications paused it again during the run, so the samples that version
reported as moving light are not used here. With the light held for the whole run (1-minute
load 6.6), the means were 4.53 ms (Plainsong) and 4.44 ms (Prism Glass), with maxima of
6.75 and 6.01 ms. That run also passed
`testHostedCustomSelectionThemeTypingStaysUnderFrameBudget` (4.790 ms) and
`PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget`.

Run it with:

```sh
make test-hosted-build XCODE_DERIVED_DATA=<dd> XCODE_ARTIFACT_DIR=<dir>
make test-hosted-shard XCODE_DERIVED_DATA=<dd> XCODE_ARTIFACT_DIR=<dir> \
  XCODE_TEST_TARGETS="PerformanceTests/AppBackedEditorPerformanceTests/testHostedPrismGlassThemeTypingStaysUnderFrameBudget"
```
