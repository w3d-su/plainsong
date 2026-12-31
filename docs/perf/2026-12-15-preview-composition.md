# Nested preview typing after composition restoration

On December 15, 2026, I compared `56204ddd89be1be5d16bba2c70332254cbd5e0eb`
with the working tree on that revision. The candidate's `bundle.js` SHA-256
was `4d1a4b0be657ddd836bd7d8e1a4bc600a8f67736228701b7eae45d4f8ffd22e6`.
The SHA-256 of `PreviewController+TextEdits.swift` was
`4fe49c5ed933c32612b2b0bbd36c538802e6bbbff5fb5f1eaa8a886a4b72d93a`.
Both builds used Xcode 27.0 (27A5194q), macOS 27.0 (26A428), arm64
Apple M1 Pro, Release with testability. Other builds ran on the same Mac.

## Source and render latency

The [nested typing probe](../evidence/2026-12-15-preview-line-sync/PreviewLineTiming.swift)
inserts alternating `x` and `臺` into `parent` in a list with two items named
`same`. Each insertion waits for the exact source and matching render. The clock
starts at programmatic insertion. The two endpoints are the accepted source
edit and the render completion callback. Each process discards six warm-ups
and measures 30 insertions. The [samples](../evidence/2026-12-15-preview-composition/samples.csv)
are in nanoseconds, in baseline, candidate, candidate, baseline order.
The table pools 60 insertions per arm and reports milliseconds with nearest-rank p95.

| Endpoint | Build | Median | p95 | Maximum | ≥16 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Source | Baseline | 2.559 | 6.311 | 21.324 | 2 |
| Source | Candidate | 2.344 | 4.599 | 14.504 | 0 |
| Render | Baseline | 4.268 | 9.535 | 42.115 | 2 |
| Render | Candidate | 3.840 | 8.213 | 17.366 | 2 |

Every insertion reached the expected source. Two candidate renders took at
least 16 ms. The [physical typing gate](../release-performance.md) stays open.
Neither timestamp includes physical key delivery or display presentation.
The one-minute load average ranged from 22.87 to 24.28 across the four starts.
The timings do not establish the latency of an active input method.

## Reproduction

For each revision, export `Packages/MarkdownCore`, `Packages/PreviewKit` and
`App/Resources/preview` into a scratch directory. Include the candidate's local
changes in its copy. Copy `PreviewLineTiming.swift` into
`Packages/PreviewKit/Tests/PreviewKitTests/` on both arms. Build each arm,
keeping its matching bundle in place when running its executable.

```sh
swift build --package-path Packages/PreviewKit --build-tests -c release \
  -Xswiftc -enable-testing --disable-index-store -j 2
xcrun xctest -XCTest PreviewKitTests.PreviewLineTiming/testNestedTyping \
  Packages/PreviewKit/.build/release/PreviewKitTests.xctest
```

The candidate also passed `PreviewDetachedCompositionTests` and
`PreviewTextEditTests` in Release, 13 tests in all. The native test selects
from the parent into the nested item, marks `ㄊ`, renders an earlier deletion,
and commits `臺`. The restored item stays on line 28. The next `Z` changes
that item alone. The disabled-controller test checks refusal both before the
first valid message and after an accepted edit. Hardware Zhuyin was not exercised.
