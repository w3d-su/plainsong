# macOS editor typing after the PR 384 review

The [release typing gate](../release-performance.md) remains open. The hosted probe
ends at `NSWindow.displayIfNeeded()`. Physical keystroke to screen must stay below
16 ms, and a regression blocks release even inside that budget.

## Builds

On December 13, 2026 the same 8-core Apple M1 Pro ran macOS 27.0 (26A428) and
Xcode 27.0 (27A5194q). Each arm used a separate Release build with testability
enabled, running on arm64. The app sources came directly from the revisions below.
There were no local integration changes from the December 12 experiments.

| Arm | Source |
| --- | --- |
| main | `7df339a47db47121e441250f852341709f93d806` |
| original | PR 384 at `da4722587d4c11384152bacc90b0cdc020ad752e` |
| fixed | The original PR plus the local EditorKit and MarkdownCore source changes identified below |

The local fix has no commit ID. Its production patch SHA-256 is
`c9284438e1bc0ca4e460165fab08b973840ff75e201a4195abe1933e4b1b7fd9`.
To check the patch against a checkout including the fix, run

```sh
git diff --full-index --binary da472258 -- Packages/EditorKit/Sources Packages/MarkdownCore/Sources | shasum -a 256
```

## Test host

Xcode's UI automation initialization timed out during the Debug suite. Subsequent
`xcodebuild test-without-building` sessions stopped responding before tests began.
The measurement uses `xcrun xctest` in **all three arms**. The linked bundle contains
the arm64 Release object files from the app and PerformanceTests. It runs the same
public SwiftUI editor, AppKit window and document binding in an XCTest process.
App launch, the normal app sandbox and hardware key delivery are outside the probe.
The exploratory Xcode and standalone runs are excluded.

## Direct comparison

The 12 launches ran in order M O F F O M F M O O M F. One-minute load at launch
ranged from 6.97 to 11.77. No compiler or additional test suite was scheduled for
this comparison. System load was often above the eight-core count. These are
diagnostics under variable load. A separate attempt to start each arm at a
one-minute load of 8 or below timed out after two minutes before the first launch.
The quiet-host comparison remains open. Each row contains 96 events per arm, split evenly
between insertion and deletion. Cells show **main / original / fixed** in milliseconds,
except for the counts in the final column. The p95 is the nearest rank.

| Operation | Median through update | Median through display call | p95 through display call | Display call ≥16 ms |
| --- | ---: | ---: | ---: | ---: |
| Heading | 7.791 / 7.701 / 8.947 | 7.798 / 7.709 / 8.957 | 9.150 / 10.885 / 11.791 | 1 / 0 / 0 |
| Letter | 7.891 / 11.030 / 11.012 | 7.899 / 11.042 / 11.022 | 10.498 / 16.567 / 16.847 | 0 / 6 / 7 |
| Direct LF | 9.692 / 11.276 / 11.712 | 9.699 / 11.286 / 11.722 | 12.308 / 16.028 / 16.155 | 0 / 6 / 6 |
| Return | 9.776 / 11.393 / 11.692 | 9.783 / 11.401 / 11.703 | 15.200 / 21.778 / 17.716 | 3 / 7 / 10 |
| Chinese EOF | 12.508 / 15.474 / 13.108 | 12.516 / 15.485 / 13.118 | 27.457 / 20.373 / 20.408 | 8 / 42 / 20 |

**Keep the PR in draft.** Fixed had higher median times through the display call
than main in all five rows. Original had 61 of 480 events at or above 16 ms,
fixed had 43 and main had 12. The reduction from original to fixed came from
the Chinese tail case. The 48 tail insertions alone took 14.326 / 15.521 / 13.435 ms
at the median. Tail deletions took 11.187 / 15.138 / 12.824 ms. The data cannot
isolate the cause of slower ordinary editing. Main includes seven intervening
commits since `109a5f0d`, the common base. A matched-base ablation would be needed
to attribute the changes to individual optimizations.

The [individual timings](../evidence/2026-12-13-editor-typing/samples.tsv) include
the launch number, starting load and operation. All 1,440 samples passed the
correctness checks. In a separate run of `PerformanceBudgetTests` with the built
test resources, the maximum visible highlight times on 1 MiB Markdown were
8.895 / 8.639 / 8.510 ms and on MDX were 10.718 / 10.495 / 10.339 ms. The built-in
typing handler checks passed on all arms. Their shorter interval omits work in
the public editor update.

## Workload

Each process hosted the public editor with an app-backed session, line numbers off
and an 800 by 840 point window. Each of five fresh sessions alternated an insertion
and Backspace 13 times with an 80 ms wait after each edit. The first pair warmed up
the session. The test checked the caret and session version on every edit, waited
for the first highlight and a revision advance after the last edit, and compared
the final UTF-8 bytes to the original.

The English fixture has 18,725 copies of a 56-byte paragraph. The heading case
adds `#` at the start and toggles the following space. Letter, direct LF and a
synthetic Return key event target paragraph six. The tail case inserts `字` at
the end of 23,000 Traditional Chinese lines (1,127,000 bytes, 391,000 UTF-16 units).
The timer starts just before the editor call. `update_ms` includes yielding to
SwiftUI and laying out the host. `display_ms` also includes the test's update
generation check and the subsequent window display call. The initial smoke test
found that 350 ms could expire before the first tail highlight. All reported arms
use the same bounded wait for that condition outside the timed interval.

## Isolated UTF-16 lookup

[Offset.swift](../evidence/2026-12-13-editor-typing/Offset.swift) times only
`String.UTF16View.index(_:offsetBy:)`. It constructs a fresh native string outside
the timer, alternates the starting end, verifies the index and discards one warm-up
pair. Each cell is the median of 40 [samples](../evidence/2026-12-13-editor-typing/offsets.txt)
in nanoseconds. These measurements
were taken during other builds and exclude string copying, replacement and display.

| UTF-8 bytes | UTF-16 units before EOF | From start | From end |
| ---: | ---: | ---: | ---: |
| 112,700 | 0 | 153,125 | 42 |
| 112,700 | 1 | 253,792 | 312.5 |
| 112,700 | 100 | 240,646 | 186,604 |
| 1,127,000 | 0 | 2,270,812.5 | 583.5 |
| 1,127,000 | 1 | 1,518,416.5 | 291.5 |
| 1,127,000 | 100 | 1,655,667 | 1,537,729 |

Starting at the nearer end helped most at EOF and one unit before it. The 100-unit
case still scaled with document length on this toolchain. Splicing can still copy
the underlying buffer.

## Reproduction

Use three disposable source copies named `main`, `original` and `fixed` under
one directory. Prepare their pinned preview dependencies. Copy the scripts and Swift sources in
[the evidence directory](../evidence/2026-12-13-editor-typing/) into their parent
directory and run the following there. Each source copy receives the same
test-only change to the height in `makeHostedFixture`.

```sh
set -eu
root="$PWD"
for arm in main original fixed; do
  cd "$root/$arm"
  cp "$root/ReviewTyping.swift" PerformanceTests/
  sed -i '' 's/width: 800, height: 240/width: 800, height: 840/' \
    PerformanceTests/AppBackedEditorPerformanceTestSupport.swift
  make generate
  xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests \
    -configuration Release -destination 'platform=macOS,arch=arm64' \
    -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$root/$arm-dd" \
    ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=NO build-for-testing
done
cd "$root"
bash link-tests.sh
swiftc -O Offset.swift -o offset-probe
./offset-probe
python3 compare.py
```

The measured builds reused local pinned package checkouts with
`-clonedSourcePackagesDirPath` and limited concurrent build jobs to three or four.
`compare.py` runs one test per process in sequence. It requires
all 120 recorded edits per process and a successful XCTest result.
For the separate handler and highlight probes, copy each built test bundle's
`Contents/Resources` into the corresponding standalone test bundle's `Contents/`
and run `xcrun xctest -XCTest PerformanceBudgetTests/<method> <arm>/PerformanceTests.xctest`
using `testTypingLatencyStaysUnderFrameBudget` and
`testVisibleRangeHighlightUpdateAfterEditStaysUnderBudgetForLargeMarkdownAndMDX`.

## Regression checks

On `da472258`, changing the font size from 13 to 19 and switching from WYSIWYG
to source while `ㄓ` was marked left 13-point text, folded delimiters and a
replacement snapshot after committing `中`. An inactive restart also suppressed
the next observation. Both tests failed before the fix and passed afterwards.
The run uses programmatic marked text. A physical Zhuyin session remains untested.

The shared Debug package run of `make -k test SHARED_PACKAGE_BUILD=1` failed the
WYSIWYG highlight and apply check at 132.186 ms during other builds. A focused
SwiftPM run passed all 25 selected tests including the same check at 28.961 ms.
Two subsequent isolated runs measured 28.606 and 24.882 ms. The full SwiftPM
EditorKit rerun measured 26.160 ms and reported 646 tests, seven skipped and
zero failures. The 50 ms budget is unchanged. These Debug retries cannot establish
Release latency. The full `make test` remains incomplete because the Xcode
UI and app-hosted runs could not finish.

The original one-highlight scheduling test failed 10 of 10 times at 840 points
on fixed. The reported range grew from 4,368 to 4,424 UTF-16 units. The revision
assertion passed. After the timing runs, a test-only rebuild compared both versions
in one binary at each height. The old setup passed 3/3 at 240 points and 0/3 at
840 points. Waiting for a stable nonempty viewport before the measured edit passed
10/10 at each height. The test still checks for one new revision, one document
version advance, the exact final text and an unchanged viewport. The production
debounce stays at 20 ms.
