# Typing with preview checkbox selection recovery

The [2026-12-22 comparison](2026-12-22-preview-scroll-sync-typing.md) measures the current
revision against main with scroll sync attached.

- Date: 2026-12-12
- Revisions: PR #346 before the review fix (`0dfe9fba`) and after (`75ef6453`).
- Environment: macOS 26.6.2 (25G83), Xcode 26.6 (17F113), virtual Apple M4 Pro,
  12 cores, 16 GB. Release with testability enabled.
- Fixture: `Fixtures/large-1mb.md`. Two rounds, reversing order in round two.
- Result: both diagnostics passed their 16 ms assertions in all four runs. Neither
  measures physical keystroke-to-screen latency, so the
  [release gate](../release-performance.md) remains unverified.

The fix runs on preview clicks, not ordinary input. Hosted timings include the
scheduled SwiftUI update. The final five columns are maxima for synchronous
editing-behavior decisions (200 iterations for plain text and newline, 50 for
pairing and JSX). All timings are in ms.

| Run | 1-min load | Hosted ordinary | Pair | Marked max | MD plain | Newline | Pair trigger | MDX plain | JSX |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Before 1 | 18.61 | 3.811 | 3.063 | 4.728 | 0.001 | 0.025 | 0.158 | 0.001 | 0.070 |
| After 1 | 18.65 | 3.785 | 2.707 | 2.878 | 0.002 | 0.026 | 0.107 | 0.001 | 0.073 |
| After 2 | 17.39 | 2.795 | 2.515 | 2.489 | 0.002 | 0.021 | 0.120 | 0.001 | 0.228 |
| Before 2 | 16.88 | 4.001 | 2.697 | 2.692 | 0.001 | 0.018 | 0.130 | 0.001 | 0.085 |

Build in each checkout with separate `DD` directories, then repeat the test command
in the order above:

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$DD" -destination 'platform=macOS,arch=arm64' \
  ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO build-for-testing
xcodebuild test-without-building -xctestrun "$DD"/Build/Products/PerformanceTests_*.xctestrun \
  -derivedDataPath "$DD" -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget
```
