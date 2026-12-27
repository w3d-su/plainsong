# Typing latency after dismissing exact-only language completions

- Date: 2026-12-12
- Commit: `3f78524`
- Environment: macOS 26.6.2, Apple M4 Pro VM, Xcode 26.6, Debug
- Fixture: `Fixtures/large-1mb.md`; §12 typing budget: 16 ms
- Procedure: after `make generate`, run the hosted typing test:

```sh
xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug \
  -onlyUsePackageVersionsFromResolvedFile \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget test
```

| Input | Iterations | Maximum (ms) |
|---|---:|---:|
| Markdown plain | 200 | 0.004 |
| Markdown newline | 200 | 0.165 |
| Markdown pair | 50 | 0.488 |
| MDX plain | 200 | 0.001 |
| MDX JSX trigger | 50 | 0.118 |

Pass: all five maxima were below 16 ms. This covers the Mac editing hot path,
not completion window rendering, physical keyboard events or iOS latency.
