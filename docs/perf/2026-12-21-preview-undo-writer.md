# Mac Preview Undo with writer ownership and rollback checks

Both original Release probes passed in all 96 launches of the corrected
production revision `707cd7f4f2da82c7e2a7560e6dd5d6ac66ff1053`. Its largest
hosted update was 11.088 ms. The same code integrated with main passed in
all 32 launches, with a maximum of 7.910 ms.

**No later commit of this PR has been measured, and several change the typing path.**
`cb9d1b1a` records whether typing already asked for the writer, `17fbcc56` resumes undo
registration before each native edit, and `21e6f7f1` marks composition commits. PR #346
was then merged from main. By inspection, a keystroke at the current revision gains only
flag checks, and `testUndoAtTheCurrentRevisionDoesNotCompareTheText` checks that it adds
no whole-text comparison. That is not a latency result. Repeat both probes on the revision
to be merged before relying on the numbers below for it.

Across the five builds, 511 of 512 XCTest invocations passed. The one failed
test was on the unmodified merge base, launch 8 of block AB 4. Ordinary input
took 18.275 ms and pair insertion took 20.911 ms. Both exceeded the 16 ms
budget. The baseline failure and its matched launch are included below.

**The [typing gate](../release-performance.md) remains open.** In the additional
continuous workload, 120 of 1,280 updates on the merge base and 135 of 1,280 on
the corrected PR reached or exceeded 16 ms. Their maxima were 43.734 and 50.171 ms.
These are diagnostic measurements. No physical key-to-screen latency was measured,
and these samples cannot establish the absence of a regression.

## Revisions and method

I repeated the [original probes](2026-12-15-preview-undo-routing.md) after the
[reconciliation fix](2026-12-21-preview-reconciliation-undo.md) and writer checks.
I measured arm64 Release builds on December 21, 2026 (UTC+8), on an Apple M1 Pro
with 16 GB on AC power, macOS 27.0 (26A428), Xcode 27.0 (27A5194q). Compiler logs
confirmed `-O`, whole-module optimization and testability for EditorKit, Plainsong
and PerformanceTests. Each build had its own source archive and DerivedData.
CI timing exemptions were off. Each block held the shared test lock.

| Build | Revision |
| --- | --- |
| A, PR merge base | `7746177f6fc6df51b08a5518ccba12cd392adfb6` |
| P, published PR #399 | `d5c8ff9f15d758faa8f738fe1685cbed38e4db88` |
| B, corrected PR | `707cd7f4f2da82c7e2a7560e6dd5d6ac66ff1053` |
| M, main at comparison | `2d7fdfb00d3c4b4a3db8f5e26372a09854e63bc7` |
| I, tree from `git merge-tree --write-tree M B` | `2d9e47847c68e01929348f8d85ee4053e8faec3f` |

All five builds used identical measurement sources, test plans and bundled copies
of `Fixtures/large-1mb.md` (1,048,962 bytes). The hosted test reconciles a stale
composition, then measures ordinary insertion, automatic pair insertion and
the maximum of three marked updates and a commit. Times include the scheduled
SwiftUI update and layout. The test checks the source and rejects instrumented
whole-source comparisons on current-revision edits. The handler maximum covers
700 iterations across plain Markdown, newline, pair, plain MDX and JSX trigger.

Each block used `ABBA BAAB ABBA BAAB BAAB ABBA BAAB ABBA`, substituting the
two builds under comparison and reversing the labels in even blocks. Each
letter is a fresh process. I checked the binaries before and after each block.
All times are milliseconds. Each pair comprises adjacent launches. Paired
change is the median of corrected minus baseline times within pairs, regardless
of launch order. Slower counts positive differences. The 95% intervals use
ordered paired differences and a two-sided binomial sign test for a median.
They are descriptive because sequential measurements on a shared Mac may
be correlated.

## Original probes

The one-minute load average at launch ranged from 5.92 to 28.45. No samples were
removed. The four input rows give launch medians and maxima, paired differences
and their intervals, and the number of pairs slower on the corrected build.

Against the merge base, the corrected build had slightly higher overall medians
for ordinary, pair and marked input. For each of the three, it was slower in
exactly half of the matched pairs. Pair insertion was slower in the first three
blocks and faster in the fourth. Against the published PR, the paired changes
were +0.0585 ms for ordinary input and +0.249 ms for pairs. All intervals in
these three comparisons include zero.

### PR merge base and corrected PR

| Input | A median / max | B median / max | Paired change | 95% interval | Slower |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 5.0405 / 18.275 | 5.146 / 8.574 | -0.0125 | -0.451 to +0.26 | 32/64 |
| Pair | 2.0475 / 20.911 | 2.1415 / 5.839 | -0.018 | -0.495 to +0.54 | 32/64 |
| Marked maximum | 5.543 / 11.105 | 5.545 / 8.687 | -0.0335 | -0.364 to +0.595 | 32/64 |
| Handler maximum | 0.2315 / 1.707 | 0.226 / 0.642 | -0.0025 | -0.027 to +0.014 | 31/64 |

### Published and corrected PR

| Input | P median / max | B median / max | Paired change | 95% interval | Slower |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 5.0735 / 5.882 | 5.202 / 11.088 | +0.0585 | -0.242 to +0.7 | 18/32 |
| Pair | 2.1775 / 4.205 | 2.133 / 5.52 | +0.249 | -0.286 to +0.879 | 19/32 |
| Marked maximum | 5.6595 / 9.105 | 5.7135 / 6.359 | -0.109 | -0.829 to +0.282 | 12/32 |
| Handler maximum | 0.224 / 0.405 | 0.234 / 0.557 | +0.0025 | -0.03 to +0.039 | 16/32 |

### Main and its integration with the corrected PR

| Input | M median / max | I median / max | Paired change | 95% interval | Slower |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 5.081 / 5.612 | 4.984 / 7.625 | -0.0625 | -0.66 to +0.454 | 15/32 |
| Pair | 2.048 / 4.342 | 2.41 / 4.586 | +0.127 | -0.51 to +1.658 | 17/32 |
| Marked maximum | 5.5095 / 6.395 | 5.4195 / 7.91 | +0.167 | -0.487 to +0.501 | 18/32 |
| Handler maximum | 0.2305 / 0.31 | 0.2265 / 0.302 | +0.004 | -0.035 to +0.025 | 16/32 |

### Paired changes by block

The entries below are median changes for 16 launch pairs each, in milliseconds.

| Block | Ordinary | Pair | Marked maximum | Handler maximum |
| --- | ---: | ---: | ---: | ---: |
| AB 1 | -0.2345 | +0.3075 | +0.1795 | +0.0025 |
| AB 2 | -0.0855 | +0.1095 | -0.3135 | -0.001 |
| AB 3 | -0.0125 | +0.317 | -0.1765 | -0.0235 |
| AB 4 | +0.507 | -0.9675 | +0.132 | 0 |
| PB 1 | +0.038 | +0.386 | -0.028 | +0.025 |
| PB 2 | +0.194 | +0.0445 | -0.244 | -0.0255 |
| MI 1 | -0.432 | +0.1755 | +0.1425 | -0.0075 |
| MI 2 | +0.069 | -0.007 | +0.167 | +0.0105 |

## Continuous input diagnostic

I also checked repeated input using separate builds of A and B (K and L) with
the same temporary test file, `PreviewUndoKeyboardDiagnostic.swift` (SHA-256
`086bef65e8c99d4b5d0d75b961182270e6da4efbe5b4ca8143b5a95bf960efae`).
The production sources were unchanged.

Each test prefixed the fixture with `abc\n` in an 800 × 240 pt public editor,
waited 300 ms and laid it out. At a target spacing of 90 ms between starts, one
test alternated ten synthetic x and ten Backspace `keyDown` events. The other
used `insertText` to auto-pair an opening parenthesis after the first character
and remove the pair, ten times. Both checked revisions, edited text, exact final
UTF-16 content and zero instrumented full-source comparisons. Updates include the
handler, a yield and layout. They exclude event delivery and display refresh.

After observing updates of at least 16 ms on both builds, I repeated the first
32-launch block with the builds exchanged. The tables include both blocks.
The first reports nearest-rank p95 across 320 events per action per build
and pairs the per-launch medians. The second separates the first update from
the next 19 in each test and counts updates at or above 16 ms.

All 128 functional test invocations in 64 launches passed. One-minute load
averages ranged from 4.19 to 36.11. The median start gap was 92.530 ms
(range 90.157 to 492.557 ms). Before the yield and layout, 25 handlers on K
and 27 on L took at least 16 ms. Their maxima were 39.863 and 44.182 ms.

| Action | Stage | K median / p95 / max | L median / p95 / max | Paired change | 95% interval | L slower |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| x | Handler | 3.4092 / 19.6030 / 39.8627 | 3.2955 / 21.8738 / 44.1824 | +0.0088 | -0.2528 to +0.3206 | 17/32 |
| x | Update | 12.8007 / 24.5252 / 43.7345 | 12.5713 / 29.1877 / 50.1715 | +0.1986 | -1.2893 to +1.0976 | 17/32 |
| Backspace | Handler | 3.0315 / 9.0962 / 15.8930 | 3.2268 / 9.6198 / 18.5335 | +0.2439 | -0.5161 to +0.5879 | 19/32 |
| Backspace | Update | 10.9802 / 18.3368 / 31.8868 | 11.2425 / 18.0989 / 27.0535 | +0.4250 | -0.0865 to +1.6675 | 21/32 |
| Pair | Handler | 2.3987 / 4.7282 / 7.3432 | 2.4775 / 4.9300 / 6.7519 | +0.0196 | -0.2607 to +0.2568 | 17/32 |
| Pair | Update | 10.5436 / 15.4775 / 32.3064 | 10.8098 / 15.7159 / 19.4197 | +0.3645 | -0.5631 to +1.4498 | 18/32 |
| Remove pair | Handler | 2.4315 / 3.7220 / 13.9058 | 2.3932 / 3.6926 / 7.5635 | +0.0242 | -0.1489 to +0.2313 | 16/32 |
| Remove pair | Update | 10.9079 / 15.4015 / 23.1371 | 10.9469 / 15.2403 / 20.1502 | +0.3284 | -1.3322 to +0.8578 | 20/32 |

| Test | Operation within test | n per build | K median / p95 / max | L median / p95 / max | K ≥16 | L ≥16 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Key | First | 32 | 23.664 / 39.029 / 43.734 | 29.864 / 43.409 / 50.171 | 26 | 30 |
| Key | 2 through 20 | 608 | 11.578 / 19.524 / 39.177 | 11.499 / 18.406 / 27.054 | 75 | 84 |
| Pair | First | 32 | 12.411 / 18.499 / 19.579 | 12.498 / 18.187 / 19.420 | 8 | 8 |
| Pair | 2 through 20 | 608 | 10.566 / 15.094 / 32.306 | 10.810 / 15.298 / 20.150 | 11 | 13 |

All four paired update medians were higher on L. Backspace was slower in
21/32 pairs, by a median 0.425 ms. The first x update moved by −0.993 ms
in block 1 and +10.423 ms in block 2. Across both blocks its paired median
was +4.607 ms (interval −0.524 to +9.779). Later keyboard updates also crossed
16 ms. The load, variation in start gaps and differences between blocks make
attribution uncertain. I retained every sample, including the 492.557 ms start
gap on K. That gap measures time between starts.

## Commands for the original probes

In each source tree, set `dir` to its own absolute DerivedData path. Run the build
once and the second Xcode command once per letter in the sequence.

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

For the additional local diagnostic, the build included the test-only file
described above and used the same settings. I replaced the two filters with
the following methods of `PerformanceTests/AppBackedEditorPerformanceTests`.

- `testPreviewUndoKeyboardDiagnostic`
- `testPreviewUndoRepeatedPairDiagnostic`
