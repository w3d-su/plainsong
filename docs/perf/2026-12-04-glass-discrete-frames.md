# WindowServer CPU with discrete glass animation frames

On an M1 Pro, a frontmost 1280 × 800 pt Plainsong window used 5.2% less total
WindowServer CPU with the final Glacier Glass renderer and 10.6% less with Dusk
Glass. An earlier comparison observed 5.1% and 10.6% respectively. Preparing the
layers for another glass window was about 3.4× faster. These measurements do not
establish a 100× rendering speedup.

## Full application

- Measured on December 4, 2026, on an Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0
  (27A5194q), Debug, Retina. Both builds used `Fixtures/kitchen-sink.md`.
- The original was built from `97682707`. The candidate sampled the same drift, opacity
  and scale curves at 100 ms intervals and submitted them as repeating discrete Core
  Animation keyframes. Both builds requested 10 fps. The blur, gradient layers, film
  grain, text, animation durations and accessibility settings used the same code.
- Build each revision with `make build XCODE_DERIVED_DATA=<separate directory>`.
  The original, candidate and control app copies had separate bundle identifiers and
  ad hoc signatures. Launch each with `PLAINSONG_DEBUG_WORKSPACE_SEARCH_FIXTURE=ws4a-render-<id>`,
  `-Plainsong.settings.appAppearance dark`, and `-Plainsong.settings.editorTheme glacier-glass`
  (`standard` for the control). Open a copy of the fixture in each app. The checked
  View menu item and window title confirmed the theme and document in all three.
- Hide the two other copies and bring the sampled app to the front. After three seconds
  of settling, read `ps -p <pid> -o time=` for WindowServer and the app twice, 12 seconds
  apart. Divide the CPU time difference by elapsed wall time and multiply by 100.
  Check foreground activation each second and window size at both ends of the sample.
  Every Glacier and Dusk sample retained focus and the same window size.

### Glacier Glass, dark appearance

| Order | Theme and build | WindowServer CPU % | App CPU % |
|---:|---|---:|---:|
| 1 | Standard, control | 49.63 | 0.00 |
| 2 | Glacier, original | 53.24 | 0.00 |
| 3 | Glacier, discrete | 50.33 | 0.00 |
| 4 | Glacier, discrete | 52.11 | 0.08 |
| 5 | Glacier, original | 53.16 | 2.62 |
| 6 | Standard, control | 50.78 | 0.08 |
| 7 | Glacier, discrete | 50.28 | 2.63 |
| 8 | Glacier, original | 52.74 | 2.65 |
| 9 | Glacier, original | 53.87 | 0.00 |
| 10 | Glacier, discrete | 49.39 | 2.64 |
| 11 | Standard, control | 51.04 | 0.72 |

The control alone ranged from 49.63% to 51.04%. The earlier
[glass backdrop comparison](2026-12-04-glass-theme-backdrop.md) ran with a different
desktop workload. Its baseline cannot be subtracted from these measurements.

### Dusk Glass, light appearance

The same procedure used `dusk-glass` and `light`, with the standard theme in light
appearance as the control. Each build contributed two samples.

| Order | Theme and build | WindowServer CPU % | App CPU % |
|---:|---|---:|---:|
| 1 | Standard, control | 48.43 | 0.64 |
| 2 | Dusk, original | 53.20 | 0.00 |
| 3 | Dusk, discrete | 50.60 | 0.40 |
| 4 | Dusk, discrete | 52.73 | 0.79 |
| 5 | Dusk, original | 62.37 | 3.65 |
| 6 | Standard, control | 50.90 | 1.83 |

WindowServer averaged 57.79% with the original, 51.67% with discrete frames and
49.67% with the standard theme. The observed drop was 6.12 percentage points (10.6%).
The original samples differed by 9.17 points. More runs would be needed to estimate
the magnitude reliably. WindowServer CPU includes the entire desktop, and these
samples do not measure GPU time or frame latency.

### Final build with shared frames and grain

The final build also shared the grain image and sampled animations across windows.
We repeated the frontmost-window comparison against `97682707`. A sample was eligible
only if the app stayed active at every check and its window measured 1280 × 800 pt
at both ends. The checked theme and fixture title matched in each app. The baseline
desktop load changed between the initial and final runs, so each comparison uses its
own controls.

| Appearance | Build | Eligible WindowServer CPU samples, % | Mean, % |
|---|---|---|---:|
| Glacier, dark | Standard | 59.27, 62.73 | 61.00 |
| Glacier, dark | Original | 68.06, 68.54, 65.05 | 67.22 |
| Glacier, dark | Final | 64.78, 64.68, 61.77 | 63.74 |
| Dusk, light | Standard | 55.15, 47.30, 46.97 | 49.81 |
| Dusk, light | Original | 57.67, 56.26, 58.15, 58.47 | 57.64 |
| Dusk, light | Final | 56.56, 50.32, 51.67, 47.51 | 51.52 |

Glacier's final sample means differed by 3.47 percentage points (5.2%). The order was
control, original, final, final, original, control, final, original, original, final,
control. Samples 1, 2 and 4 lost foreground activation (57.46%, 49.84% and 56.66%).
Dusk used the same order with original and final exchanged. All 11 samples retained
focus. The mean dropped by 6.12 percentage points (10.6%). The standard theme varied
by 8.18 points during this run, which limits the precision of the estimate.

## Opening another glass window

The 12-second WindowServer samples began after the window settled. A separate
`swiftc -O` probe timed the main-thread work needed to create a Glacier layer tree,
lay it out at 1280 × 800 pt with a scale of 2, and enable its animations. It checked
that the tree had grain and three arc animations, then flushed the Core Animation
transaction outside the timed interval. Each process discarded five warm-ups and
timed 100 new trees. The builds ran in the order original, discrete, shared, shared,
discrete, original.

| Implementation | First run median, ms | Second run median, ms |
|---|---:|---:|
| Original animation | 0.222 | 0.224 |
| Discrete frames sampled for each window | 0.652 | 0.658 |
| Discrete frames and grain shared across windows | 0.068 | 0.065 |

The shared version made this part of opening a subsequent window about 3.4×
faster than the original. The first glass window generates the grain image and
the first animated window samples the standard curves. Each window owns its layers
and playback clock. The probe excludes AppKit window creation and first presentation.
Repeating only the first tree construction in ten fresh processes per build gave
medians of 16.98 ms for the original and 16.62 ms for shared frames. The ranges
overlapped (9.00–41.96 and 8.10–26.43 ms), so the first-window result is inconclusive.

## Rendering and motion checks

In a separate AppKit window showing just `GlassBackdropView`, we tried rasterizing the
glow at reduced resolution and caching the static overlay at screen resolution. These
reduced offscreen frame time, but in the visible window they used 50–53% WindowServer
CPU, in the same range as the original. Discrete frames reduced CPU in that trial
without allocating a full-window bitmap. The final app retains its original gradients,
grain tile resolution and compositing layers.

For a motion comparison we sampled the six light layers' Core Animation presentation
values in both builds at 0, 0.1, 0.3, 3.9, 7.2, 13.7, 23.0, 31.1, 41.9, 55.4 and
69.3 seconds, just after the tick. Across those forward and reverse samples, differences
were below 0.002 of a layer's diameter in each anchor coordinate, 0.005 opacity and
0.00035 scale. On a reverse leg a discrete animation holds a neighboring sample for up
to one tick. `GlassBackdropViewTests` checks the sample spacing, cubic midpoint,
intensity, repeat and pause behavior. `GlassContrastTests` covers the rendered palettes.

The builds measured above gave each animation as many values as key times, a shape Core
Animation's discrete mode does not define: it takes one more key time than values and
says inappropriate key times are ignored. The animations now have key times at every
100 ms from 0 to 1 and one value fewer, each shown until the next key time.
`GlassBackdropViewTests` checks that shape and the sampled values. If the old key times
were ignored, the old values would have been spaced evenly over the same duration: a frame
every 99.0 ms (the 9.5 s breathe) to 99.8 ms (the 41 s drift) instead of 100 ms. The frame
rate and the WindowServer CPU samples above were not re-measured with the corrected shape.

## Typing and test coverage

On the build with shared frames and grain, the hosted editor loaded `Fixtures/large-1mb.md`
and measured five insertions per window in the order standard, Glacier, Glacier, standard.
Glacier's light was moving. Each of its ten samples met the 16 ms typing budget.

| Theme | Insertion times, ms | Maximum, ms |
|---|---|---:|
| Standard | 6.576, 4.040, 4.830, 3.658, 4.712, 6.162, 3.426, 5.012, 3.845, 4.691 | 6.576 |
| Glacier Glass | 6.494, 3.777, 4.892, 3.686, 4.650, 4.431, 5.640, 5.457, 3.036, 5.484 | 6.494 |

All 25 glass-specific EditorKit tests passed, including independent playback across
two windows, contrast, and reduced motion. The hosted app passed the backdrop and
accessibility case and all four glass preference cases. The JavaScript preview suite
passed all 283 tests when run separately.

`make test` completed its package tests and sandbox checks. Its hosted app bundle
reported 1,253 cases (14 skipped) and its performance bundle 48 (8 skipped), both
with zero failures. The combined command exited with status 2 after Xcode's UI
runner timed out enabling automation, before it could run a UI case. Running the
same UI bundle on its own with parallel testing disabled passed all 31 cases.
