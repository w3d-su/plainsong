# Typing over the animated ASCII Glass backdrop stays under the frame budget

- Date: 2026-12-03
- Commit: the `phase3-ascii-glass-theme` change, measured as a working tree on `d3997b56`
- Environment: macOS 27.0, Xcode 27.0, Apple M1 Pro, Debug hosted test (the app host)
- Fixture: `Fixtures/large-1mb.md`; agent.md §12 keystroke → screen budget, < 16 ms
- Procedure:
  `xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedASCIIGlassTypingOverAnimatedBackdropStaysUnderFrameBudget
  test`, then the same filter twice with `test-without-building`
- Result: pass. Median hosted keystroke over the moving backdrop 3.7–4.8 ms, over the
  still backdrop 3.9–4.2 ms; the worst single keystroke was 9.8 ms.

The test opens the 1 MiB fixture in the hosted editor with the ASCII Glass syntax theme
(clear background), puts an `ASCIIGlassBackdropView` behind it in the same window, types
5 warm-up keystrokes, and then types 40 pairs. In each pair one keystroke lands while the
artwork runs and one while it is paused. Each sample is `measureHostedUpdate`: the
insertion plus the scheduled SwiftUI update it causes. Alternating the arms puts both
under the same machine load, which ran high during these runs (another session was
building and testing).

| Run | 1-minute load | Animated median / max (ms) | Still median / max (ms) |
|---|---|---|---|
| 1 | 30.7 | 3.743 / 5.222 | 4.005 / 5.373 |
| 2 | 20.0 | 4.825 / 5.778 | 3.925 / 5.928 |
| 3 | 20.0 | 4.444 / 9.770 | 4.219 / 7.445 |

The arms differ by less than the spread between runs: the animated median is lower in
run 1 and higher in runs 2 and 3. That matches the design: the backdrop commits its
animations to Core Animation once and does no main-thread work per frame
(`docs/decisions/2026-12-03-ascii-glass-theme.md`). The test asserts the animated
median, not the maximum, against 16 ms. One keystroke that a busy machine delays says
nothing about the theme. As with the other frame-budget tests, an overrun is
informational on CI.

Not covered: the work the WindowServer and render server do to composite the frosted
glass and the moving layers, which happens outside the app process. The test window's
occlusion was not controlled. Even so, the test resumes and pauses the artwork itself,
so the app-side work it measures does not depend on whether frames reached the screen.
