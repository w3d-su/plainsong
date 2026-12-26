# Input checks for language completion at document boundaries

The first December 15, 2026 comparison uses main `c8eda469`, the completion
integration `d3789457` (B) and `c696d312` (H). B includes `395d040b` from
PR #387. Compare H with B to isolate the new boundary handling. The comparison
with main includes all the earlier completion work. A later build integrates
the [rapid typing update](2026-12-15-completion-refresh.md) at `b1441758`.

## Functional checks

The MarkdownCore cases check first-line BOM handling through UTF-8 and UTF-16
storage, CRLF indentation, replacement ranges and suppression of language
suggestions inside closed YAML frontmatter. The ranking case checks that a
typed identifier occupies one of 50 rows. EditorKit drives the completion list,
cancellation, a stale row, selecting `sw` and typing the full name `Swift`.
On an iPhone 17 Pro simulator running iOS 27, all nine `IOSSourceEditorInputTests`
and seven shared completion and scanner tests passed. The UIKit case added in
`7a7234f8` types a mixed-case fence before a CRLF suffix and checks the complete
UTF-8 text and UTF-16 caret. It adds only test code to the measured revision.

```sh
swift test --package-path Packages/MarkdownCore --filter 'Completion|MarkdownFenceScanner'
swift test --package-path Packages/EditorKit --filter 'Completion'
```

The first aggregate `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1`
on `7a7234f8` passed all three `TypedFenceCompletionTests`, 10 selected
Mac app tests and 301 preview tests. EditorKit had one Debug budget failure
in the large image thumbnail highlight test. Its five measurements were
77.267, 18.860, 18.196, 106.844 and 18.804 ms against a 50 ms limit. The
same binary passed in isolation with 16.183, 16.836, 15.835, 16.044 and
15.885 ms. The remaining four packages, tooling and sandbox checks passed
separately. The cause of the first miss is unresolved.

```sh
python3 Scripts/ci/package-workspace.py test EditorKit \
  WYSIWYGImageThumbnailI8PerformanceGateTests/testI8VisibleRangeRecomputeWithImageFoldingStaysUnderFiftyMilliseconds
```

After incorporating B's pending request refresh (`f2585937`), the aggregate
on `baebc37b` found a race in the completion test. The test queued automatic
lookups for each character and also called the completion delegate directly.
A later callback could replace the request between the assertions about
cancellation and row selection. Both assertions failed again on an isolated
run. An intermediate control at `6cfa33a0` tested per-character requests
through `CompletionProbeTextView` and inserted the language in one edit for
manual lookups. The latter path still used the native text view, suggestion
list and Return. The app and Release performance tests were unchanged by
this test adjustment.

In [25 repetitions per test](../evidence/2026-12-15-fence-completion/completion-repeats.json),
the original cancellation case failed 23 times. The eight other cases passed
every time. On `6cfa33a0`, all ten cases passed all 25 repetitions.
Run these commands on `baebc37b` and again on `6cfa33a0` to
compare the same two suites. The failure rate depends on task scheduling.

```sh
export PACKAGE_TEST_OUTPUT="$PWD/build/fence-repeats"
make build-package-tests SHARED_PACKAGE_BUILD=1
plan=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["plan"])' "$PACKAGE_TEST_OUTPUT/inventory.json")
xcodebuild -xctestrun "$plan" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PACKAGE_TEST_OUTPUT/runs/EditorKit" -parallel-testing-enabled NO \
  -test-iterations 25 -only-testing:EditorKitTests/TypedFenceCompletionTests \
  -only-testing:EditorKitTests/CompletionFenceTriggerTests test-without-building
```

The thumbnail test on `baebc37b` also exceeded its 50 ms budget. Its maxima
were 57.864 ms in the aggregate and 51.738 ms in isolation. The 567
MarkdownCore cases, 10 selected Mac host cases, 301 preview tests, tooling
and sandbox checks passed. The complete rerun on `6cfa33a0` passed with
2,056 package cases including 11 skips, 10 Mac host cases and 301 preview
tests. The thumbnail maximum on that run was 19.610 ms.

## Rapid typing and cancellation

The integration at `b0463e55` includes the queued refresh from `b1441758`
and restores per-character typing in the cancellation and Return test.
It also checks rapid edits after the initial BOM. In the
[two repeat runs](../evidence/2026-12-15-fence-completion/rapid-repeats.json)
the ten trigger and selection cases each passed 25 times on `b0463e55`
and 25 times on `e58d043a`, for 500 executions across both builds.
The cancellation case that failed 23 times in the earlier run now passed
all 50 attempts with automatic lookups enabled.

A separate focused run on `b0463e55` passed 43 of 44 cases. The failing
coordinator test called the preflight delegate without changing the text.
The new trigger waits for the edit to be applied. At `c730708f` the test
inserts through the native text view and checks both the resulting text
and the presence or absence of a request. `e58d043a` moves shared test
helpers into their own file. Both revisions have the same app and package
sources as `b0463e55`.

On `e58d043a` the focused run passed all 18 MarkdownCore and 26 EditorKit
cases. The repeat command above passed 250 of 250. The following aggregate
passed with 2,065 package cases (11 skipped), 10 selected Mac app tests,
301 preview tests, tooling and sandbox checks. The Debug thumbnail maximum
was 18.500 ms. A separate iOS 27 simulator run on the integrated sources
passed all 18 shared scanner and completion cases and all nine native
`IOSSourceEditorInputTests`.

```sh
targets="PlainsongTests/EditorFindUITests/testFindQueryFieldCoordinatorLeavesMarkedTextCommandsToInputContext"
targets="$targets PlainsongTests/PreviewCheckboxWritebackLineTests PlainsongTests/PreviewIntegrationTests"
targets="$targets PlainsongTests/AppStateTests/testPreviewCheckboxWritebackUpdatesOnlyRequestedTaskLine"
targets="$targets PlainsongTests/AppStateTests/testPreviewCheckboxWritebackIgnoresStaleRenderVersion"
make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1 XCODE_TEST_TARGETS="$targets"
```

## Release procedure

The machine was an eight-core M1 Pro with 16 GiB, macOS 27.0 (26A428) and
Xcode 27.0 (27A5194q). All builds used `Fixtures/large-1mb.md`, the same package
pins and the `PerformanceTests` tree `8bae363f6010adca29cf9b4525aafe9ccc4912f6`.
The runner verified the source blobs in an isolated checkout, built each
revision in turn, and saved a copy of `Release` and the test plan for each
revision before launching the first test. Use absolute paths for the local
package checkouts, build directory and saved test plan.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  -clonedSourcePackagesDirPath "$packages" -derivedDataPath "$derived" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 4 \
  ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
  build-for-testing
xcodebuild -xctestrun "$spec" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$derived" \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```

Each process measures five typing scenarios over 700 decisions and six hosted
edits, including four marked-text updates. The [budget](../release-performance.md)
is below 16 ms. This checks ordinary editor input. Opening a suggestion list,
physical IME input and key-to-screen latency need different measurements.

## Initial comparison

All 12 relevant launches passed both tests. The [launch records](../evidence/2026-12-15-fence-completion/launches.tsv)
keep the original process numbers from the five-build order `main E B F H`,
its reverse twice and the original order again. E and F were separate task
writeback comparisons. One-minute load ranged from 15.31 to 21.96.

| Metric in ms | Main median | B median | H median | Main max | B max | H max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 5.808 | 3.626 | 5.605 | 5.867 | 5.007 | 5.911 |
| Automatic pair | 5.719 | 5.358 | 3.983 | 6.137 | 7.511 | 6.163 |
| Slowest marked-text update | 6.217 | 5.611 | 5.206 | 8.142 | 6.343 | 5.990 |

The slowest hot-path decision took 0.821 ms on main, 0.212 ms on B and
0.507 ms on H. B and H used [byte-identical test executables](../evidence/2026-12-15-fence-completion/binaries.tsv).
The main test binary differed, although the arm64 instruction dump from
`xcrun otool -arch arm64 -X -s __TEXT __text` had the same SHA-256 across
all five builds, `b057fa2eb7ec0e66afe40b0576b804e98815baf1c3239191fabc02ebbff14d49`.
Ordinary insertion took 1.979 ms longer at the median than B and 0.203 ms
less than main. The second comparison reused the same products with a different order.

## Balanced repeat

The [repeat](../evidence/2026-12-15-fence-completion/repeat.tsv) ran
`main B H F`, `B F main H`, `F H B main`, `H main F B`, then those four
blocks in reverse block order. Every arm occupied every position twice.
The relevant 24 launches all passed. The slowest hosted value was 10.436 ms
on main, 5.400 ms on B and 7.778 ms on H. One-minute load ranged from
28.23 to 77.17.

| Hosted median in ms | Main | B | H |
| --- | ---: | ---: | ---: |
| Ordinary insertion | 5.252 | 4.215 | 5.078 |
| Automatic pair | 4.874 | 4.021 | 3.305 |
| Slowest marked-text update | 5.704 | 4.779 | 5.508 |

Within the eight four-process blocks, H was slower than B on ordinary insertion
in five and on the slowest marked-text update in eight. The medians of the
paired differences were +0.404 and +0.406 ms. Against main, the corresponding
counts were two and three, with paired medians of −1.151 and −0.286 ms.
The largest hot-path decision on H was an MDX trigger at 2.664 ms.

## Fixed host path

The [third series](../evidence/2026-12-15-fence-completion/same-path.tsv)
cloned the saved Release product and test plan into the same temporary location
before every launch and verified the original binary hashes. The block order
was `H F B main`, `B H main F`, `main B F H`, `F main H B`, `B main H F`,
`H B F main`, `main F B H`, `F H main B`. All 24 relevant launches passed.

| Hosted median in ms | Main | B | H |
| --- | ---: | ---: | ---: |
| Ordinary insertion | 4.911 | 4.829 | 5.164 |
| Automatic pair | 4.559 | 3.289 | 4.358 |
| Slowest marked-text update | 5.623 | 5.658 | 5.559 |

The slowest H value was 8.790 ms. H was slower than B on ordinary insertion
in six of eight blocks with a paired median of +0.235 ms. For marked text the
count dropped to three of eight and the paired median was −0.138 ms. Both the
order and load changed. Launch load was 38.82–66.09, so these results cannot
attribute a change to the path alone.

## Refreshed completion baseline

The [new builds](../evidence/2026-12-15-fence-completion/final-binaries.tsv)
used main `c8eda469`, B `f2585937`, F `70066857` and H `baebc37b`. The build
command added `ONLY_ACTIVE_ARCH=YES ARCHS=arm64`. All four used the same
performance test sources. B, F and H shared the same test executable. The
arm64 instruction dump matched across all four, with SHA-256
`cdbba623dca97ac531c432d43e047c72cfe21eb21e842c108a926852f1bc32de`.
The run repeated the fixed path order, checking the app, test binary and
test plan against their saved hashes before each process.

| Hosted metric in ms | Main median | B median | H median | Main max | B max | H max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 6.321 | 5.864 | 5.830 | 7.371 | 6.641 | 7.786 |
| Automatic pair | 5.162 | 3.849 | 5.934 | 7.312 | 7.362 | 7.018 |
| Slowest marked-text update | 6.245 | 6.501 | 5.881 | 9.265 | 19.806 | 8.223 |

In the [launch records](../evidence/2026-12-15-fence-completion/final.tsv),
all eight H and eight main launches passed both tests. B exceeded the budget
on marked text in launch 16 at a one-minute load of 80.89. That row is
included. Relevant load ranged from 16.09 to 81.72. H's largest hot-path
decision took 0.255 ms. Ordinary insertion was slower than B in four of
eight blocks, with a paired median of +0.098 ms. Automatic pairing was
slower in six of eight against each control. Its paired medians were
+1.648 ms against B and +1.056 ms against main.

The [repeat with the same binaries](../evidence/2026-12-15-fence-completion/final-repeat.tsv)
used the same order and one shared launch path in a fresh directory. All
32 processes passed both tests. One-minute load ranged from 42.28 to 60.48.
H's largest hosted update was 8.096 ms and the slowest hot-path decision
was 0.430 ms.

| Hosted median in ms | Main | B | H |
| --- | ---: | ---: | ---: |
| Ordinary insertion | 5.075 | 5.310 | 5.266 |
| Automatic pair | 5.117 | 3.492 | 3.574 |
| Slowest marked-text update | 5.438 | 5.554 | 5.388 |

The paired ordinary insertion median was +0.292 ms against main and
−0.171 ms against B. Pair insertion was slower in two blocks against main
and four against B, with paired medians of −0.814 and +0.391 ms. These
processes still used `baebc37b`, before the rapid typing update.

## Integrated Release result

The [final builds](../evidence/2026-12-15-fence-completion/integrated-binaries.tsv)
used main `c8eda469`, B `f2585937` and H `c730708f`. The only subsequent
source change at `e58d043a` moved EditorKit unit test helpers. The app,
package production sources and performance tests are identical between the
two H revisions. The build again used `ONLY_ACTIVE_ARCH=YES ARCHS=arm64`.
The B and H test executables matched byte for byte. All three arm64
instruction dumps had the same digest as in the refreshed baseline.

The runner used one launch path and verified the app, probe and test plan
before every process. The order covered all six permutations in consecutive
blocks of three, `main B H`, `H B main`, `B H main`, `main H B`, `H main B`
and `B main H`. One-minute launch load ranged from 5.48 to 12.77.
Both tests passed on [all 18 launches](../evidence/2026-12-15-fence-completion/integrated.tsv).
Each build contributed 4,200 typing decisions and 36 hosted edits. The
largest typing decision took 0.301 ms on main, 0.273 ms on B and 0.266 ms
on H. All measured edits stayed below the 16 ms budget.

| Hosted metric in ms | Main median | B median | H median | Main max | B max | H max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 4.587 | 5.168 | 5.142 | 5.536 | 5.816 | 5.802 |
| Automatic pair | 4.835 | 4.080 | 3.729 | 5.210 | 5.830 | 4.895 |
| Slowest marked-text update | 4.931 | 5.427 | 5.256 | 7.925 | 5.847 | 5.985 |

The ordinary insertion median across H launches was 0.555 ms higher than
main's. The two slower H blocks differed by +2.120 and +1.632 ms.
Within blocks H was slower than main twice and slower than B four times.
The median of the six paired differences was −0.159 ms against main and
+0.321 ms against B. Automatic pairing had paired medians of −0.890 and
−0.159 ms respectively. The slowest marked-text update had paired medians
of −0.067 and −0.141 ms. These small samples establish a pass for the two
measured tests. Order, load and the differing directions of the ordinary
insertion results leave the size and direction of any change uncertain.
Physical input, popup latency and display presentation remain unmeasured.
The [typing gate](../release-performance.md) remains open. Staying under
16 ms in a hosted test cannot waive a regression. The
[cancellation follow-up](2026-12-15-completion-cancellation.md) repeats the
comparison with these three binaries and the review fixes in a fourth arm.
