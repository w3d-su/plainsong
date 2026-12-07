# Glass themes backdrop: typing latency and window-server cost

- Date: 2026-12-04, Asia/Taipei; typing runs 16:28, window-server samples 16:30-16:33,
  10 fps against 5 fps 18:05-18:09.
- Commit: `b9665355` (`phase3-prism-glass-theme`) for typing and the themes; the 5 fps
  build changed only `GlassMotion.standard`'s frame rates.
- Environment: Apple M1 Pro (16 GB), macOS 27.0 (26A428), Xcode 27.0 (27A5194q), arm64,
  Debug. The Mac was short of memory (87 MB free, 6 GB in the compressor): the 1-minute
  load was 55-80 during the typing runs and fell from 36 to 23 during the first
  window-server samples, and from 14 to 7 during the frame-rate comparison.
- Fixture: `Fixtures/large-1mb.md` for typing, against the project-reference.md §12 keystroke budget of
  16 ms; `Fixtures/kitchen-sink.md` in a 1280 × 800 pt two-pane window with the inspector
  open for the window server (dark appearance for the themes, light for the frame rates).
- Procedure: below.
- Result: **pass**. Typing on 1 MiB over Glacier Glass's moving light stays under the 16 ms
  budget (at most 8.3 ms), in the same range as the standard theme in the same runs. The
  app process stays at 0-1.1% CPU with every theme. While the light moves, WindowServer
  takes about 12 to 24 points of one core more than with the standard theme; Frosted
  Glass, whose blur does not move, about 1. Halving the light's frame rate to 5 fps did
  not measurably lower that. §12 has no window-server budget; this is recorded for
  comparison.

## Typing

`PerformanceTests/AppBackedEditorPerformanceTests/testHostedGlassThemeTypingStaysUnderFrameBudget`
mounts the 1 MiB fixture in the hosted editor twice per theme, alternating the order
(standard, glass, glass, standard), and times five ordinary insertions in each with the
same `measureHostedUpdate` the other hosted typing gates use. Glacier Glass is the theme
timed: it has the blur, the blur limit and the light, Dusk differs from it only in colors,
and Frosted adds no animation. The glass fixtures put the editor, with its clear background,
over `ThemeBackdropBackground` and set the backdrop's `keepsMovingForTesting`: the test host
is never the active app, so its window's occlusion and activation notifications would
otherwise hold the light still. The test checks that the light is still moving after the
timed insertions.

Ten insertions per theme per run, in ms. The runs followed each other right after a hosted
build and the glass hosted tests.

| Run | Theme | Samples | Mean | Max |
|---|---|---|---:|---:|
| 1 | Plainsong | 6.185 5.295 5.533 3.287 5.024 4.401 5.074 4.033 6.422 6.982 | 5.22 | 6.98 |
| 1 | Glacier Glass | 6.432 7.068 6.333 6.264 4.812 8.279 6.159 3.592 3.055 5.167 | 5.72 | 8.28 |
| 2 | Plainsong | 8.001 6.626 4.272 6.550 6.323 5.559 6.181 6.058 4.102 4.983 | 5.87 | 8.00 |
| 2 | Glacier Glass | 6.912 3.810 5.110 3.502 4.396 6.212 5.605 3.965 5.831 6.825 | 5.22 | 6.91 |

Every sample is under the 16 ms budget, and the two themes overlap within each run. Both
themes ran about a millisecond slower than in the Prism Glass runs this branch recorded
earlier the same day, at a load of 6.6 to 18.

## Window server

A Debug build re-signed as `app.plainsong.uicheck`, launched with
`PLAINSONG_DEBUG_WORKSPACE_SEARCH_FIXTURE=ws4a-visual`, was the active app with its window
in front of the others, and the theme was switched from the View menu between samples.
Each sample is the second report of
`top -l 2 -s 20 -pid <app> -pid <WindowServer> -stats pid,cpu` (a 20 s average), with
`lsappinfo front` read before and after it.

| Order | Editor theme | WindowServer % | App % |
|---|---|---:|---:|
| 1 | Plainsong | 49.2 | 0.5 |
| 2 | Glacier Glass | 65.8 | 0.0 |
| 3 | Frosted Glass | 50.4 | 0.0 |
| 4 | Dusk Glass | 61.6 | 0.0 |
| 5 | Plainsong | 41.2 | 1.1 |

Another app became active before sample 5 ended, so the comparison uses sample 1: the
moving light adds 16.6 (Glacier) and 12.4 (Dusk) points, and Frosted's still blur 1.2.
There is one sample per theme, and WindowServer's level swings with everything else on
screen, so treat the differences as approximate.

Prism Glass, the opaque light this branch first proposed, added 1.6 to 2.0 points with the
same animations at the same 10 fps, and the blur alone adds about one. The cost is the two
together: each frame of moving light has the window server composite the blur, the blur
limit's blend and the light again across the whole window. That reading comes from these
samples, not from a profile of the window server. The light holds still while Plainsong is
not the active app or its window is minimized or fully covered, so the cost applies only
while someone is working in it. The app's own share is the one that bears on typing: the
animations are committed once and interpolated by the window server, so the main thread
does nothing per frame.

## 10 fps against 5 fps

A second build with the light at 5 fps (`minimumFrameRate` 4, `maximumFrameRate` 6,
`preferredFrameRate` 5), re-signed as `app.plainsong.uicheck.fps5`, ran beside the 10 fps
build. Both showed Glacier Glass in the light appearance with the same document, layout
and window frame. They took turns as the active app in the order A B B A A B B A, each
brought to the front 3 s before its 20 s sample, with the standard theme before and
after.

| Order | Build | WindowServer % |
|---|---|---:|
| Before | 10 fps build, Plainsong theme | 48.7 |
| 1 | 10 fps | 62.6 |
| 2 | 5 fps | 73.0 |
| 3 | 5 fps | 72.7 |
| 4 | 10 fps | 72.3 |
| 5 | 10 fps | 58.8 |
| 6 | 5 fps | 61.5 |
| 7 | 5 fps | 59.7 |
| 8 | 10 fps | 72.5 |
| After | 10 fps build, Plainsong theme | 48.3 |

Another app became active during sample 5, which is left out. The app's own share was
0.0% in every other sample. Against the mean of the two baselines (48.5), the moving light
added 20.6 points at 10 fps (62.6 to 72.5) and 18.2 at 5 fps (59.7 to 73.0). Both builds'
samples sit near 60 or near 72, so something else on screen moved WindowServer's level
more than the frame rate did. Three and four samples cannot separate a few points, but
the drop of about 10 points that a cost in proportion to the rate would give is not
there. At 5 fps the light would also change a pixel by up to two levels in 8 bits per
frame instead of one in dark glass (0.6 instead of 0.3 in light glass), computed from the
palettes' gradient stops and the drift's peak speed. The light stays at 10 fps.

Run the typing measurement with:

```sh
make test-hosted-build XCODE_DERIVED_DATA=<dd> XCODE_ARTIFACT_DIR=<dir>
make test-hosted-shard XCODE_DERIVED_DATA=<dd> XCODE_ARTIFACT_DIR=<dir> \
  XCODE_TEST_TARGETS="PerformanceTests/AppBackedEditorPerformanceTests/testHostedGlassThemeTypingStaysUnderFrameBudget"
```
