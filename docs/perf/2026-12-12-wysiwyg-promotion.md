# WYSIWYG promotion after thumbnail and layout changes

- Date: 2026-12-12
- Commit: `9754210` including main `7df339a`
- Environment: macOS 26.6.2 (25G83), Xcode 26.6, Apple M4 Pro (Virtual), 16 GB,
  SwiftPM Debug. One-minute loads 23.80, 22.30, 21.15; not a quiet machine.
- Fixture: `Fixtures/large-1mb.md`. Same presented ranges as the
  [December 1 gate](2026-12-01-wysiwyg-viewport-gate-presented-range.md): 6,232 UTF-16
  units single file, 4,156 folder. Highlight and attribute apply, not in-window layout.
- Procedure: in `Packages/EditorKit`, after building tests, run three times:

```sh
swift test --skip-build --filter 'testWYSIWYGVisibleRangeFoldRecomputeStaysUnderHighlightBudget|WYSIWYGLinkPerformanceGateTests|testI8VisibleRangeRecomputeWithImageFoldingStaysUnderFiftyMilliseconds|WYSIWYGViewportPerformanceGateTests|testTypingOnLargeFixtureStaysUnderBudgetWhileThumbnailLoadsAreInFlight'
```

| Samples (ms) | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| B10 | 26.451 | 20.677 | 22.961 |
| L8 | 14.641, 13.947, 14.425 | 12.187, 13.922, 14.694 | 14.221, 18.306, 17.448 |
| I8 | 15.600, 21.129, 16.096, 16.099, 15.032 | 15.396, 14.252, 15.416, 16.216, 11.781 | 16.417, 15.275, 15.707, 15.277, 14.942 |
| In-flight typing max (50 iterations) | 0.006 | 0.003 | 0.002 |
| Single file | 27.301, 23.217, 22.559 | 24.284, 26.770, 22.499 | **59.950**, 22.470, 31.220 |
| Folder | 18.440, 26.458, 20.159 | 20.927, 26.099, 26.194 | 19.050, 31.418, 17.613 |

Result: B10, L8, I8 and folder passed (<50 ms). Single file failed once.
Three more `swift test --skip-build --filter WYSIWYGViewportPerformanceGateTests`
runs during package builds all passed (single-file maxima 35.313, 27.968, 32.238 ms;
folder 32.503, 22.180, 22.787 ms). The outlier's cause is undetermined.
The typing hot-path probe passed (<16 ms); it does not measure the first post-IME
cleanup or keystroke-to-screen latency. These Debug checks are not
[Release acceptance](../release-performance.md).
