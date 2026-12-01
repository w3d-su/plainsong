# The production-viewport gate takes its range from the presented layout

- Date: 2026-12-01
- Commit: `44e3c41c` (branch `phase3-wysiwyg-promotion-prep`) plus the test-only change in
  this commit
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4, Apple M1 Pro,
  16 GB, Debug (`swift test`), 1-minute load 8-20 (the Mac was running other work)
- Fixture: `Fixtures/large-1mb.md`; agent.md §12 highlight budget, < 50 ms visible range
- Procedure: in `Packages/EditorKit`, `swift build --build-tests`, then
  `swift test --skip-build --filter WYSIWYGViewportPerformanceGateTests` three times, each a
  fresh process. The raw-layout rows are the same command on a second worktree at `44e3c41c`.
  The full EditorKit suite (`swift test`) ran once with the change.
- Result: pass. The single-file range is 1.5% smaller than the raw-layout range and the
  folder-workspace range is 34% smaller, so the raw-layout gate overstated the request; the
  timed cost is unchanged.

## Why the range changed

The 2026-12-01 review of `44e3c41c` found that the gate derived its "production" range
from a windowed editor that had only the zero-width delegate installed: no highlight, no
fold attributes and no image presentation, and none of the app's editor chrome. Production
requests the padded viewport of the presented layout, where folded links and emphasis
rewrap lines and an image placeholder makes its line as tall as its canvas (240 pt at this
width).

The windowed editor now gets `MarkdownTextView.makeNSView`'s chrome with the app defaults
(line-number gutter, 1.25 line height). Each pass applies the shipped link-folding highlight
over the requested range, then the image presentation from its fold plan, and the viewport
is read again; the range is taken once the viewport lies inside a presented range. Every run
settled after one presentation pass. The gate checks that the measured viewport holds folded
delimiters and, in a folder workspace, the caret paragraph's image as a missing-file
placeholder (the fixture's images do not exist). It measures both workspace kinds, because
a single file gets no image loader and so has the larger range. The derivation window is
ordered out before the samples run.

The timed part is unchanged: highlight and attribute apply over the range in a separate
scroll view outside the window.

## Ranges (UTF-16 units)

| Derivation | Visible | Request | Highlighted |
|---|---:|---:|---:|
| Raw layout (before this change) | 3,162 | 6,324 | 6,419 |
| Presented, single file | 3,116 | 6,232 | 6,264 |
| Presented, folder workspace | 2,078 | 4,156 | 4,165 |

## Timings, max of 3 after a warm-up

| Run | Load | Single file | Folder workspace |
|---:|---:|---:|---:|
| 1 | 16.1 | 29.701 ms | 25.422 ms |
| 2 | 15.1 | 30.482 ms | 31.574 ms |
| 3 | 14.1 | 38.485 ms | 27.166 ms |
| Full suite | 13-24 | 29.664 ms | 27.958 ms |

Raw samples (ms): single file `[29.701, 28.484, 29.071]`, `[30.482, 28.872, 28.044]`,
`[36.560, 38.485, 27.957]`, full suite `[29.664, 28.690, 27.372]`; folder
`[25.422, 21.635, 22.533]`, `[31.574, 24.032, 24.809]`, `[27.166, 24.158, 24.768]`, full
suite `[27.958, 25.527, 22.791]`.

Raw-layout gate in the same session: `[30.686, 28.040, 29.259]` at load 8,
`[29.197, 44.488, 28.178]` at load 18 and `[30.583, 28.736, 30.464]` at load 17.

## Full suite

588 tests, 7 opt-in skips, 1 failure: L8 at 71.056 ms while the load rose from 13 to 24.
L8 runs before this gate and shares nothing with it; it passed twice alone right after at
load 20. This is the contention failure the 2026-10-24 audit already recorded for L8.
