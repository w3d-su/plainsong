# macOS Preview Undo after source reconciliation

The [follow-up comparison](2026-12-21-preview-undo-writer.md) includes the
writer checks and the handling of refused keystrokes and IME commits.

On December 21, 2026 (UTC+8), I compared PR #399 at
`d5c8ff9f15d758faa8f738fe1685cbed38e4db88` (A) with the reconciliation fix at
`ef5157f5b5b87fb66c184087bf674e155bed5bc6` (B). Both ran as arm64 Release on an
Apple M1 Pro with 16 GB RAM, macOS 27.0 (26A428) and Xcode 27.0 (27A5194q).

All 256 XCTest cases passed in 64 launches per build. No measured input reached
16 ms. The slowest hosted update was 7.552 ms on A and 6.523 ms on B.
The [physical key-to-screen and no-regression gates](../release-performance.md)
remain open. The measurements end before display refresh and cannot rule out a
small regression.

## Results

Times are in milliseconds. The first two columns give the median and maximum
across launches. The paired column is the median of B minus A for adjacent
launches, which can differ from the difference of the two overall medians.

| Input | A median / max | B median / max | Paired B − A | B slower |
| --- | ---: | ---: | ---: | ---: |
| Ordinary | 5.010 / 5.928 | 5.019 / 6.297 | +0.088 | 35/64 |
| Pair insertion | 2.1425 / 4.390 | 2.1725 / 4.449 | −0.054 | 31/64 |
| Marked text and commit, maximum | 5.346 / 7.552 | 5.5595 / 6.523 | +0.011 | 32/64 |
| Markdown and MDX handler, maximum | 0.2245 / 0.331 | 0.2275 / 0.933 | −0.006 | 30/64 |

All three hosted medians were higher on B. The direction varied across blocks.
For example, pair insertion was slower on B in the first two blocks and faster
in the last two. The largest handler sample on B was an MDX JSX trigger.
All launches are included. The machine was shared, with one-minute load averages
from 5.14 to 12.23. The shared test lock serialized cooperating builds and tests.

Each of four blocks used 32 launches. Block 1 followed the original PR sequence
`ABBA BAAB ABBA BAAB BAAB ABBA BAAB ABBA`. Its pair medians were 1.988 ms on A
and 2.0775 ms on B. I added three blocks to check that difference using the same
binaries, swapping A and B in blocks 2 and 4.

| Block | Ordinary A / B | Pair A / B | Marked maximum A / B |
| --- | ---: | ---: | ---: |
| 1 | 5.1545 / 4.9205 | 1.988 / 2.0775 | 5.4745 / 5.341 |
| 2 | 5.1365 / 5.004 | 2.0665 / 3.382 | 5.250 / 5.7455 |
| 3 | 3.839 / 5.004 | 3.2545 / 1.932 | 5.262 / 5.679 |
| 4 | 5.122 / 5.1735 | 3.4735 / 2.054 | 5.347 / 5.3125 |

## Method

I used the [same workload as the original routing check](2026-12-15-preview-undo-routing.md).
Both Release builds used `Fixtures/large-1mb.md` and the same test plan. The app-backed
test first reconciles a stale composition at an exact UTF-16 boundary. It then times
ordinary insertion, a reentrant pair, and three marked-text updates plus commit. Each
measurement ends after the scheduled SwiftUI update and layout. It checks the source
and rejects full-source comparisons on current-revision edits. The marked value is
the largest of the four updates per launch.

The handler probe records the maximum across 700 iterations per launch. Markdown
plain text, newline and MDX plain text get 200 iterations each. Markdown pair and MDX
JSX trigger get 50 each. The measurements exclude the display refresh.

I built each revision once with its own source tree and DerivedData directory on AC
power. I used the commands below with `dir` set to the corresponding absolute build
directory. Each letter starts a fresh test process. CI timing exemptions were off.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -derivedDataPath "$dir" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 4 \
  ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf build-for-testing
xcodebuild -xctestrun "$dir"/Build/Products/PerformanceTests_*.xctestrun \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -derivedDataPath "$dir" \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```
