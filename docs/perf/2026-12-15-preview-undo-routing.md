# Preview undo routing: Mac typing check

For the post-review build that also checks writer ownership and clears stale
history, see the [December 21 comparison](2026-12-21-preview-undo-writer.md).

On December 15, 2026 (PST), I compared main `7746177f` with the production changes in
`0b3d62c3` on an Apple M4 Pro VM, macOS 26.6.2 (25G83), Xcode 26.6 (17F113),
arm64 Release. The editor remembers the binding and revision of an accepted
native edit. The responder lookup runs only when AppKit asks Preview for an
Undo or Redo target.

Both tests passed in all 16 launches per build using `Fixtures/large-1mb.md`.
The hosted test checks source equality and absence of whole-source comparisons.
Times are milliseconds. Each cell gives the median and worst launch; for marked
text the input to the median is each launch's maximum.

| Hosted input | Main | Routing |
| --- | ---: | ---: |
| Ordinary | 2.955 / 4.779 | 3.080 / 5.075 |
| Pair | 1.379 / 3.576 | 1.651 / 2.462 |
| Marked text | 2.223 / 7.509 | 2.629 / 5.352 |

The largest Markdown/MDX handler sample across the five typing scenarios was
0.242 ms on main and 0.440 ms with routing. Both probes passed the 16 ms
threshold. Hosted medians were higher on the candidate, with overlapping
sample ranges. These short VM runs cannot rule out a small regression and
do not measure the [physical key-to-screen gate](../release-performance.md).

## Reproduction

Use separate working trees and DerivedData directories. Build once per tree,
then run the test command for each letter (A = main, B = routing):
`ABBA BAAB ABBA BAAB`, then `BAAB ABBA BAAB ABBA`.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -derivedDataPath "$dir" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 4 \
  ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf build-for-testing
xcodebuild -xctestrun "$dir"/Build/Products/*.xctestrun -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$dir" \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```
