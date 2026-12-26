# Preview with text editing disabled

On December 16, 2026, two standalone comparisons measured the default,
read-only preview. All 100 KB update medians were below 100 ms. The final
candidate had slower median bridge startup and a larger MDX typing outlier.
The direction of the startup and memory differences changed between runs.
The system was busy throughout. Keep the typing regression question open.

## Builds and procedure

The baseline was `aa36767b97709ab621f7493ec6adec99a87ab284`, the fetched main
at the start of the review. The candidate overlays the production changes from
`23211b71e96d4cbd4b6fd0c05f1e771b4f7cb943` and the local review fixes on that
same base. The first run preceded the additional loose-item Backspace
regression. Its 15 changed app and package source files, including the bundled
JavaScript, have manifest SHA-256
`0c19ba0ac30ba366c6dc6e43e38da35d8b9108dae3568b80ffd35a8ec772bea3`.
Compute this in the combined checkout with
`git diff --name-only aa36767b -- App AppIOS 'Packages/*/Sources/**' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256`.
The bundle grew from 821,051 to 868,253 bytes. Its SHA-256 changed from
`c3b9f00bd3496b9a4b078d37674b11f8beb887a275af69100928b27698264de6`
to `1809160968ffd2e01123897ec2b0af43d2e3a96053f1851ec6e84e886e6c14b6`.

The machine was an eight-core M1 Pro with 16 GB of RAM, macOS 27.0 (26A428)
and Xcode 27.0 (27A5194q). Both arms used arm64 Release with testability.
Build `PerformanceTests` with `make generate` and `xcodebuild -project
Plainsong.xcodeproj -scheme PerformanceTests -configuration Release
-destination platform=macOS,arch=arm64 -onlyUsePackageVersionsFromResolvedFile
ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO
build-for-testing`. Use the same scratch checkout path for both builds.
For bridge startup, time `PreviewController` construction through `isReady`
using `DispatchTime.now().uptimeNanoseconds` in the 100 KB test. This clock
excludes launching the application and ends before rendering the first document.

Xcode aborted in `IDELaunchServicesLauncher` before starting the first app
test. For this series, `swiftc -O -whole-module-optimization` compiled the
same `PerformanceBudgetTests.swift` and `PerformanceResourcePreflight.swift`
for each build. Each XCTest bundle linked that build's Release package
objects and included its corresponding `PerformanceTests` resources.
Run the following selection in a fresh `xcrun xctest` process in ABBA BAAB
order, where A is main and B is the candidate.

```sh
selection=PerformanceTests.PerformanceBudgetTests
xcrun xctest -XCTest "$selection/testOpening500KBMarkdownToEditorFirstPaintStaysUnderBudget,$selection/testPreviewRenderFor100KBMarkdownAndMDXStaysUnderBudget,$selection/testTypingLatencyStaysUnderFrameBudget,$selection/testZZZMemoryWithEightWarmSessionsAndTwoLiveWebViewsStaysUnderBudget" "$bundle"
```

## Initial standalone results

The [initial eight launches](../evidence/2026-12-16-preview-editing-off/standalone.tsv)
include all three update samples per format, after priming and settling.
One-minute load was 143.24–145.54. Times are milliseconds. The memory workload keeps eight warm sessions and
two live WebKit views. Each helper reading includes two processes.

| Metric | Main median | Candidate median | Main max | Candidate max |
| --- | ---: | ---: | ---: | ---: |
| Bridge ready | 437.346 | 359.424 | 566.413 | 670.837 |
| Markdown update median | 8.852 | 5.430 | 16.714 | 8.072 |
| MDX update median | 23.464 | 16.491 | 29.375 | 19.916 |
| 500 KB load and first editor paint | 41.517 | 35.501 | 58.351 | 70.880 |
| XCTest host RSS, MB | 92.30 | 95.40 | 94.90 | 98.50 |
| WebKit helper RSS, MB | 249.90 | 251.25 | 250.90 | 253.70 |

The 32 standalone tests passed. The shortest typing path uses
`Fixtures/large-1mb.md` and records maxima for ordinary input, Return, paired
input and an MDX trigger. The worst paired insertion rose from 1.499 to
2.747 ms. These samples exclude a displayed frame. The XCTest host also
excludes the application's other windows and services. The [release
gates](../release-performance.md) for physical typing and application RSS
remain open. The native marked-text tests exercise WebKit programmatically.
Live Zhuyin input and a 1 MiB preview writeback session still need device testing.

## Final build

The final review change shares the source marker between Backspace and
render reconciliation. All 14 Swift source hashes stayed identical.
The new bundle is 868,013 bytes, 46,962 bytes larger than the baseline.
Its SHA-256 is `b2953e32885abf4681e250aa06e29a6391638db2e395cea8d7f7aaa3e8b27725`.
The new production manifest SHA-256 is
`550324226997e88f2665ac1933ab154e715642f4969c465422c68553a1694ba2`.
All 476 branch JavaScript tests and the 20 selected Release PreviewKit
tests passed. The tests include the case where dropping the empty marker
would tighten the remaining list and must be refused.

I repeated the same ABBA BAAB selection for the [final bundle](../evidence/2026-12-16-preview-editing-off/final.tsv).
All 32 standalone tests passed. One-minute load was 389.74–408.89.
The diagnostic helper count varied from 2 to 10 with other applications
running. Treat helper RSS as an approximate observation only.

| Metric | Main median | Candidate median | Main max | Candidate max |
| --- | ---: | ---: | ---: | ---: |
| Bridge ready | 383.232 | 467.742 | 468.250 | 691.329 |
| Markdown update median | 5.509 | 5.862 | 6.261 | 7.070 |
| MDX update median | 18.005 | 19.528 | 18.544 | 20.691 |
| 500 KB load and first editor paint | 40.166 | 38.137 | 50.395 | 166.452 |
| XCTest host RSS, MB | 95.15 | 94.10 | 98.30 | 97.30 |
| WebKit helper RSS, MB | 255.35 | 263.75 | 315.80 | 299.00 |

The worst paired handler rose from 0.689 to 1.558 ms and the worst MDX
JSX trigger from 0.208 to 13.353 ms. The latter came from launch 2. All
eight launches are included. The workload does not identify a cause for
the outlier, and the sub-16 ms handler times cannot close the display gate.

## Application host

The [hosted series](../evidence/2026-12-16-preview-editing-off/hosted.tsv)
used the same final Release builds with preview text editing disabled.
After the Release isolation test passed, I launched the signed test hosts
directly through Xcode's XCTest injector. The eight fresh processes used
the same ABBA BAAB order. The selection kept the file, preview and memory
tests and replaced the standalone handler test with
`AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget`.
It times ordinary input, a paired insertion and programmatic marked text
through the scheduled SwiftUI update in a public editor with a 1 MiB file.
I separated XCTest status output from the buffered measurements and checked
all four test results and the three-sample medians in every launch.

| Metric | Main median | Candidate median | Main max | Candidate max |
| --- | ---: | ---: | ---: | ---: |
| Bridge ready | 390.262 | 334.162 | 484.954 | 379.057 |
| Markdown update median | 5.411 | 6.334 | 7.212 | 9.943 |
| MDX update median | 16.867 | 19.760 | 19.211 | 22.267 |
| 500 KB load and first editor paint | 33.857 | 35.539 | 38.615 | 36.348 |
| App host RSS, MB | 161.45 | 154.30 | 172.70 | 158.20 |
| Two WebKit helpers, MB | 256.55 | 253.10 | 267.30 | 263.90 |
| Ordinary input | 4.767 | 5.704 | 5.511 | 7.705 |
| Paired insertion | 6.049 | 4.254 | 6.149 | 6.922 |
| Marked text maximum | 7.313 | 6.473 | 8.248 | 7.882 |

All 32 tests passed. Each candidate update median was below 100 ms, first
paint below 300 ms and app RSS below 400 MB. The candidate had higher
median update times in both formats and higher ordinary input time.
One-minute load was 225.56–234.75. The bridge clock excludes process launch
and first render. These eight samples cannot rule out a typing regression or
establish the end-to-end delay on a physical display.
