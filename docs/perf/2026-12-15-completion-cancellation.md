# Completion cancellation and ordinary input

**The [typing gate](../release-performance.md) remains open.** The review
build passed both Release probes in all 24 blocks. Ordinary insertion
was slower than the original main build in 13 of 24 blocks and slower
than B in 15. The data still allow a regression. A sub-16 ms hosted
measurement cannot clear the veto. Against the later main build the
paired median changed direction between the first iteration (+0.2785 ms)
and the median of eight iterations per process (−0.1440 ms).

## Four-way comparison

All [96 launches](../evidence/2026-12-15-completion-cancellation/launches.tsv)
passed both tests. One-minute load at launch ranged from 11.375 to 29.292.
The table uses milliseconds. Each cell gives the median and maximum across
that arm's 24 launches.

| Hosted edit | Main | B | H | Fixed |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 4.7515 / 6.495 | 4.6585 / 6.580 | 5.0545 / 6.010 | 5.1225 / 6.273 |
| Automatic pair | 4.9450 / 9.641 | 5.1215 / 7.158 | 5.4045 / 6.232 | 4.5205 / 6.732 |
| Slowest marked-text update | 5.0360 / 9.238 | 5.2680 / 8.208 | 5.3645 / 6.731 | 5.2025 / 7.087 |

Subtract each control from the fixed build **within the same block**,
then take the median of those 24 differences. A positive value means
the fixed build took longer. Subtracting the pooled ordinary medians
instead gives +0.3710 ms against main, +0.4640 ms against B and +0.0680 ms
against H.

| Hosted edit | Control | Paired median (ms) | Slower blocks | Median interval (ms) |
| --- | --- | ---: | ---: | ---: |
| Ordinary insertion | Main | +0.2500 | 13/24 | −0.183 to +0.932 |
| Ordinary insertion | B | +0.3075 | 15/24 | −0.436 to +1.059 |
| Ordinary insertion | H | +0.0925 | 13/24 | −0.560 to +1.052 |
| Automatic pair | Main | −0.6475 | 10/24 | −1.758 to +0.745 |
| Automatic pair | B | −0.5070 | 9/24 | −1.747 to +0.538 |
| Automatic pair | H | −0.4620 | 9/24 | −1.988 to +0.538 |
| Slowest marked-text update | Main | +0.0195 | 13/24 | −0.595 to +0.948 |
| Slowest marked-text update | B | +0.0150 | 12/24 | −0.686 to +0.790 |
| Slowest marked-text update | H | +0.0805 | 12/24 | −0.734 to +0.422 |

The intervals use the seventh and eighteenth sorted differences. For
independent observations from a continuous distribution the binomial
coverage is 97.73% per comparison. These blocks ran on one Mac under
varying load, so the intervals describe uncertainty and cannot establish
equivalence. All nine include zero. Load exceeded the 5.48–12.77 range of
the earlier run, so the two runs are kept separate.

The largest individual editing decision took 0.279 ms on main, 0.318 on
B, 0.379 on H and 0.385 on the fixed build. The decision probe exercises
`EditingBehaviorsSupport` directly. Only the hosted test drives the
coordinator through an actual text change.

## Revisions and workload

On December 15, 2026 the review build used PR #395 at
`2a09e3d62be62ca6866ddb47a7b2b94732365a46` with the five changed production
files in this patch. Their manifest SHA-256 is
`fd0e829c825d82ba3e3e7f0703da00b0745b4a91aaad7542aafd29ffcb3c12aa`.
The three changed test files have a separate manifest SHA-256 of
`f5284718abe535d5a4d0ae00f2a1d39466bded22ba412f42ce6d865d68d32957`.
Run these commands in the review checkout.

```sh
git diff --name-only 2a09e3d6 -- 'Packages/*/Sources/**' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256
git diff --name-only 2a09e3d6 -- 'Packages/*/Tests/**' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256
```

The controls were the [three archived Release builds](../evidence/2026-12-15-fence-completion/integrated-binaries.tsv)
from the [six-block comparison](2026-12-15-fence-completion.md#integrated-release-result).
`main` refers to `c8eda469`, B to `f2585937` and H to `c730708f`. H and
`2a09e3d6` have identical app, package production and performance test
sources. The comparison with H isolates the review changes. The comparison
with `main` includes the earlier completion work.

## Release procedure

The eight-core M1 Pro had 16 GiB, macOS 27.0 (26A428) and Xcode 27.0
(27A5194q). Build the candidate with the [original commands](2026-12-15-fence-completion.md#release-procedure)
and `ONLY_ACTIVE_ARCH=YES ARCHS=arm64`. Each launch used the same products
path, a fresh copy of that arm's saved products and the same two tests with
parallel testing disabled. The order was a shuffle of all 24 permutations,
with each arm in each launch position six times.

```python
import itertools
import random

orders = list(itertools.permutations(["main", "B", "H", "fixed"]))
random.Random(395).shuffle(orders)
```

The runner checked the application, test executable, test plan and bundled
`Fixtures/large-1mb.md` before every launch. All four used the same
`PerformanceTests` source tree `8bae363f6010adca29cf9b4525aafe9ccc4912f6`.
The arm64 instructions matched across the four test executables. Hashes
below use SHA-256.

| Input | Digest |
| --- | --- |
| Fixed application | `7141bf2934e99351f5d36582074bf9abc81fe3c1a8eaa658073376e71f9f6f79` |
| Fixed test executable | `f19f2f0a23c638b4fbbc69af33a80fe65793e33d99d9c0bb6f56cb4646a2664c` |
| Test plan | `c2f301bfa37332fbf5dff038868ddb009619b34c6a2751607e813cc96dc8ab42` |
| `xcrun otool -arch arm64 -X -s __TEXT __text` output | `cdbba623dca97ac531c432d43e047c72cfe21eb21e842c108a926852f1bc32de` |
| Fixture | `d174f48ea6175db568abe44e5b71e82ee92f1cf9c0ed081d8f8308cc1961d247` |

Each launch measured 700 editing decisions and six hosted edits. The
hosted timer spans `insertText` or a marked-text change, a yield to the
SwiftUI update and layout. The marked-text column records the maximum
of four updates. These probes do not capture physical input, a real input
method, popup presentation or the display refresh.

## Main after the checkbox change

Main advanced to `0ee9e8bbf159c502a4d6d74e43a90e3c43b163d8` during
review. A separate integration tree kept main's nested checkbox handling,
its Mac and iOS callers and tests, and section 7.3 of `project-reference.md`.
It retained the completion changes and section 6.5. The six conflicts
were resolved in a temporary index. The PR branch was left on its original
base. Only the checkbox helper and the Mac checkbox writeback caller
differ between the two measured candidates in Mac production code.

Both builds used the Release settings above, the same source path,
separate build directories and one shared path for launching saved
products. The runner verified each archive against its Git blobs. To
reproduce the source fingerprints at the relevant tree, run
`git ls-tree -r HEAD -- App Packages PerformanceTests Fixtures project.yml Package.resolved | grep -v '/Tests/' | shasum -a 256`.
This excludes package unit tests, which were refactored independently.

| Input | SHA-256 |
| --- | --- |
| Main source manifest | `c22dfca64f4463e922114c7c670651d2b5f2d0ea78841169ff4d6c526a6d2013` |
| Integration source manifest | `8a528e39990312a1bf73dfb436b58fa9d1e618db16493cc020a9a3605d2a9a1f` |
| Main application | `6f5468bb1cbd808170c1cca0f019fe2de57e3b15a35946060e380fce6439b350` |
| Integrated application | `0cf85ad46e6efa2f7976635497a2ed7196bb967bc022d77655f086441187e54b` |
| Main test executable | `631fa88253458397bcf98f36d20700afc52205fd7304c326de75e40ba245cd85` |
| Integrated test executable | `67b7744b605a7c1161f1e5b3cd03cbc00345985dd556e3a06fbbd22fc7bad786` |

The plan, arm64 test instructions and fixture matched the four-arm run.
Shuffle six copies of `[("base", "integrated"), ("integrated", "base")]`
with `random.Random(395).shuffle`. In each of the 12 blocks, run one
process per build with eight iterations of the hosted test.

```sh
xcodebuild -xctestrun "$spec" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$derived" -test-iterations 8 \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```

All [192 hosted iterations](../evidence/2026-12-15-completion-cancellation/paired.tsv)
passed. Launch load ranged from 9.208 to 29.741. The slowest hosted
update took 7.632 ms on the integration and 7.362 ms on main. The
table uses the median of eight measurements in each process, then
subtracts main from the integration within each block. This preserves
12 pairs. The interval uses ranks 3 and 10, with 96.14% coverage under
the same independence assumption as the four-way comparison.

| Hosted edit | Paired median (ms) | Slower blocks | Median interval (ms) |
| --- | ---: | ---: | ---: |
| Ordinary insertion | −0.1440 | 5/12 | −0.4540 to +0.3235 |
| Automatic pair | −0.2213 | 5/12 | −0.5040 to +0.7270 |
| Slowest marked-text update | −0.0713 | 6/12 | −0.7120 to +0.3695 |

Pooling all 96 ordinary insertions per build gave 5.2165 ms on main and
4.9650 ms on the integration. Restricting the paired analysis to the first
iteration in each process gave **+0.2785 ms** (7/12 slower, interval
−1.191 to +0.951). Pairing the medians of iterations 2–8 gave −0.0075 ms
(6/12 slower, interval −0.541 to +0.328). Every iteration creates an editor
and exercises IME reconciliation before the timed insertion. The split
describes process reuse. The comparison leaves the direction of a small
change unresolved.

## Regression checks

Four tests reproduced failures against the unmodified `2a09e3d6`
production sources. Cancelling a lookup left a real AppKit popup visible,
an unowned list survived caret movement or ordinary input, an abandoned
preflight triggered a later change, and the fence scanner accepted empty
input at offset zero. The fixed build passed 19 MarkdownCore and 75
EditorKit cases, including a fifth regression test for cancellation and
supersession of a queued trigger.

The [repeat counts](../evidence/2026-12-15-completion-cancellation/repeats.json)
preserve the initial 349/350 run. The window test timed out before the
**initial** popup appeared. Laying out the fixture before a manual
`complete` call gave two 350/350 runs. After sharing fixture setup, a
repeat during compilation again missed that first popup (349/350, then
350/350 and 93/94 focused). Those failures occurred before cancellation.
The production code was identical across these runs.

The fixture now types `(` after `[link]`, checks the resulting text and
caret, and awaits the editor's queued trigger before checking the window.
The two-second deadline is unchanged. The test cancels an in-flight query
while a real list is visible, reopens suggestions, supersedes a request
and checks dismissal on a caret move after removing the request.

The final test passed in **10 separate XCTest processes**. Each of the two
subsequent runs on the same Debug build passed 350/350. The ten existing
cases contributed 500 executions and the four new EditorKit cases
contributed 200, including another 50 real popup tests. These 700
executions are separate from the [historical 500 on two builds](2026-12-15-fence-completion.md#rapid-typing-and-cancellation).
The focused run on the final fixture passed 94/94. The temporary
integration passed those 94 cases plus three nested checkbox cases,
12 Mac app cases including a WebKit click in Markdown and MDX, and 303
preview tests.

The [same scoped `make -k test` command](2026-12-15-fence-completion.md#rapid-typing-and-cancellation)
passed with 2,059 passes and 11 skips in the six packages, 10 selected
Mac app cases, 301 preview cases, tooling and sandbox checks. The Debug
thumbnail maxima before and after the fixture change were 18.461 and
16.986 ms. The local aggregate excluded the full UI suite and iOS.
The CI checks referenced in the [historical report](2026-12-15-completion-refresh.md)
belong to `2a09e3d6` and predate these fixes.

To reproduce, build the shared package test plan as in the
[original repeat procedure](2026-12-15-fence-completion.md#functional-checks)
and run the first command once and the second command twice.

```sh
popup=EditorKitTests/EditorDocumentBindingLifecycleTests/testCancellingCurrentQueryClosesTheVisiblePopupAndAllowsReopening
xcodebuild -xctestrun "$plan" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PACKAGE_TEST_OUTPUT/runs/EditorKit" -parallel-testing-enabled NO \
  -test-iterations 10 -test-repetition-relaunch-enabled YES \
  -only-testing:"$popup" test-without-building

xcodebuild -xctestrun "$plan" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PACKAGE_TEST_OUTPUT/runs/EditorKit" -parallel-testing-enabled NO \
  -test-iterations 25 -only-testing:EditorKitTests/TypedFenceCompletionTests \
  -only-testing:EditorKitTests/CompletionFenceTriggerTests \
  -only-testing:EditorKitTests/PendingCompletionTests/testUnownedPopupClosesOnCaretMovementOrOrdinaryInput \
  -only-testing:EditorKitTests/PendingCompletionTests/testAbandonedPreflightCannotTriggerAnUnrelatedChange \
  -only-testing:EditorKitTests/PendingCompletionTests/testCancelledTriggerClosesOnlyItsOwnPopup \
  -only-testing:"$popup" \
  test-without-building
```
