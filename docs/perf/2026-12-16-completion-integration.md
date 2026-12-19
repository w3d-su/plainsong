# Completion on the installed document after integration

On December 16, 2026, the Release engine returned the same `Card` suggestion
in all 40 measured queries on `Fixtures/large-1mb.md`. Median query time
was 0.071 ms using the native buffer and 0.944 ms using the storage string.
The [raw samples](../evidence/2026-12-16-completion-integration/storage.tsv)
record nanoseconds in execution order.

## Revisions and method

The candidate combines `f258593747734f88ef09fcfe91f7b2d3d98accf3` with
`31f71cfd80285cbea56b1fd4911ba125a4444824`,
`6b618f6487f0f7b8447fba3f3dd32662e243ba5f`, the checkbox changes already
on main and the local review fixes. The baseline for timing was
`aa36767b97709ab621f7493ec6adec99a87ab284`. The 41 changed files under
`App`, `AppIOS` and package sources have manifest SHA-256
`05cea31ee21eb8d5d6b3e31718b79dc2f7961a920853c90f1e45609318f6b021`.
Use `git diff --name-only aa36767b -- App AppIOS 'Packages/*/Sources/**' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256`
in the combined checkout. Both builds used arm64 Release with testability
on an eight-core M1 Pro, 16 GB, macOS 27.0 (26A428), Xcode 27.0 (27A5194q).

Build the `PerformanceTests` scheme with `xcodebuild -configuration Release
-destination platform=macOS,arch=arm64 -onlyUsePackageVersionsFromResolvedFile
ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES build-for-testing` after `make
generate`. Set `products` to its Release products directory and `deps` to
the corresponding `SourcePackages/checkouts`. Run from the repository root.

```sh
swiftc -O -I "$products" -I Packages/MarkdownCore/Sources/SourceTextBuffers/include \
  -I "$deps/Yams/Sources/CYaml/include" \
  docs/evidence/2026-12-15-completion-refresh/StorageProbe.swift \
  "$products"/{MarkdownCore,SourceTextBuffers,Yams,CYaml}.o -o "$out/StorageProbe"
"$out/StorageProbe"
```

The [probe](../evidence/2026-12-15-completion-refresh/StorageProbe.swift)
queries an MDX import followed by `<Ca` before the fixture. It checks the
backing representations, warms both once and interleaves them in ten rounds.
One-minute load was 230.90. The test `testCompletionReusesOnlyTheCurrentInstalledSnapshot`
separately checks pointer identity, the real async delegate's `Card` response
on a 1 MiB multilingual document and fallback for a different view or revision.

| Engine input | Queries | Median ms | P95 ms | Max ms |
| --- | ---: | ---: | ---: | ---: |
| Storage string | 20 | 0.944376 | 1.667542 | 3.624042 |
| Installed native string | 20 | 0.070584 | 0.082750 | 0.106041 |

## Typing

The [eight fresh processes](../evidence/2026-12-16-completion-integration/standalone.tsv)
ran in ABBA BAAB order, A for main, B for the candidate. The one-minute load
was 151.05–153.58. Each XCTest bundle linked that arm's Release package
objects, `PerformanceBudgetTests.swift` and `PerformanceResourcePreflight.swift`
and included the Release test resources. Use `xcrun xctest -XCTest
PerformanceTests.PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget
"$bundle"`. The table gives the worst handler duration in milliseconds across
four launches per build.

| Input | Iterations per launch | Main | Candidate |
| --- | ---: | ---: | ---: |
| Markdown plain | 200 | 0.163 | 0.015 |
| Markdown Return | 200 | 0.979 | 0.237 |
| Markdown pair | 50 | 0.332 | 0.319 |
| MDX plain | 200 | 0.001 | 0.001 |
| MDX JSX trigger | 50 | 0.218 | 0.338 |

All eight diagnostic tests passed. The MDX trigger maximum increased.
The engine timing excludes scheduling and presenting the list. Neither
measurement includes keystroke-to-screen latency, so the [16 ms release
gate](../release-performance.md) remains open. An actual Zhuyin event
stream is a separate opt-in check.

## Application host

For [eight fresh hosted launches](../evidence/2026-12-16-completion-integration/hosted.tsv)
I used the same arm64 Release builds and ABBA BAAB order. Xcode's launcher
failed before testing, so I ran the signed test host through the Xcode
XCTest injector after the Release isolation case passed. Each process ran
`PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget` and
`AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget`.
The second case uses the public 1 MiB editor and waits for its scheduled
SwiftUI update. One-minute load ranged from 235.02 to 237.98.

| Input in ms | Main median | Candidate median | Main max | Candidate max |
| --- | ---: | ---: | ---: | ---: |
| Ordinary | 5.197 | 5.668 | 6.715 | 8.689 |
| Paired | 6.253 | 6.214 | 6.490 | 6.475 |
| Marked text maximum | 6.332 | 6.638 | 10.763 | 12.193 |

All 16 tests passed. The worst MDX trigger handler was 0.249 ms on main
and 0.244 ms on the candidate. Ordinary and marked input took longer at
the median and maximum in this small, heavily loaded sample. A fresh
low-load comparison is needed to distinguish a regression from variability.
These tests do not time a physically presented frame or real IME events.
