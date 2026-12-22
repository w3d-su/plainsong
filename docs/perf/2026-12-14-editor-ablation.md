# Release typing with the three changes in PR 384 isolated

Measured on December 14, 2026 on an eight-core Apple M1 Pro, macOS 27.0 (26A428),
Xcode 27.0 (27A5194q), arm64 Release with testability. The [release typing gate](../release-performance.md)
requires physical key-to-screen latency below 16 ms and rejects regressions.
This probe stops at the return from `NSWindow.displayIfNeeded()`. It cannot certify
pixel presentation or a hardware input method.

## Decision

Keep the native source cache and single-use highlight scheduling. Revert edge
trimming to the same highlight implementation as `main` at `c8eda469`. An identical
attribute run still skips the write. A changed run is replaced as a unit. Source
highlighting keeps the configured paragraph style when the incoming run has none.
A fold plan still owns its paragraph geometry. This gives up the [smaller deferred
layout passes](2026-12-12-layout-spikes.md) on heading removal in exchange for lower
latency on the next keystroke. No priority, debounce, scrolling or budget changes.

The [previous fixes](2026-12-13-editor-typing.md) are held constant in the PR arms.
They include current presentation settings across a deferred IME commit, the
inactive scheduler guard, nearest-end UTF-16 indexing and reuse of unchanged
observed storage. The previous review's comparison against `7df339a4` predates
`main`'s paragraph style fix in `3bc3affa`.

## Production builds

`main` was `c8eda469a28c9f457c3e6eb58aaa18e139c6b727`. `before` was the PR at
`da4722587d4c11384152bacc90b0cdc020ad752e` plus the December 13 review fixes.
`candidate` changed one production file relative to `before`, replacing
`MarkdownTextView+HighlightApply.swift` with its exact `main` counterpart. The
three builds have no optimization switches. Use the command below to verify the
production patch SHA-256. It is `c9284438e1bc0ca4e460165fab08b973840ff75e201a4195abe1933e4b1b7fd9`
for `before` and `087caff2b9d46520fc905295b0ec95218e3ae1a3c61d8c07e4c3cc4bef244816` for `candidate`.

```sh
git diff --full-index --binary da472258 -- Packages/EditorKit/Sources Packages/MarkdownCore/Sources | shasum -a 256
```

### Direct comparison against main

**Median improved in all five scenarios. The physical typing gate remains open.**
The final two-way run used `main candidate candidate main candidate main main candidate`.
The candidate was faster on all 20 comparisons of adjacent process medians for the
same scenario. The pooled median fell 12.4%. One-minute load at launch was 25.96–40.25.
These are busy-host results. An [earlier attempt](../evidence/2026-12-14-editor-ablation/quiet-attempt.txt)
with a launch ceiling of 10 timed out after 600 seconds with no samples. Its lowest
observed load was 17.83. To try the bounded run separately, use
`python3 locked.py python3 quiet.py` in the directory printed by `replay.sh`.

Each row covers 48 insertions and 48 deletions per build. Times in milliseconds
end after the display call. Cells give **main / candidate**, including nearest-rank p95.

| Input | Median | p95 | ≥16 ms |
| --- | ---: | ---: | ---: |
| Heading | 7.735 / 6.931 | 9.241 / 7.964 | 0 / 0 |
| Letter | 8.045 / 7.142 | 11.022 / 9.980 | 0 / 0 |
| Direct LF | 9.284 / 8.847 | 12.198 / 11.167 | 0 / 0 |
| Return | 9.752 / 9.256 | 12.786 / 13.016 | 0 / 2 |
| Chinese EOF | 10.690 / 8.504 | 14.552 / 11.352 | 2 / 0 |
| All 480 | 9.172 / 8.034 | 13.381 / 11.235 | 2 / 2 |

Return p95 rose 0.230 ms. Both candidate misses were Backspace after Return
in launch 3. They took 24.217 and 18.206 ms with 10.171 and 9.899 ms of
main-thread CPU. Return insertion p95 alone fell from 13.292 to 13.016 ms.
Neither run demonstrates a consistent improvement in this tail.

### Three-way comparison under variable load

Order was `main before candidate candidate before main before main candidate candidate main before`.
One-minute load at launch ranged from 8.62 to 46.34. Each row contains 96 events
per version, evenly split between insertion and deletion. Values are milliseconds
through display with nearest-rank p95. Triples follow **main / before / candidate**.

| Input | Median | p95 | ≥16 ms |
| --- | ---: | ---: | ---: |
| Heading | 7.575 / 7.882 / 6.774 | 9.322 / 10.572 / 8.315 | 0 / 0 / 0 |
| Letter | 8.154 / 10.285 / 7.115 | 12.553 / 17.376 / 11.312 | 0 / 7 / 0 |
| Direct LF | 9.752 / 12.520 / 8.945 | 12.521 / 21.295 / 11.588 | 0 / 10 / 1 |
| Return | 9.245 / 12.488 / 8.508 | 13.300 / 19.364 / 12.628 | 1 / 17 / 1 |
| Chinese EOF | 11.647 / 13.124 / 8.732 | 15.423 / 23.605 / 11.629 | 3 / 21 / 0 |
| All 480 | 9.216 / 11.400 / 7.964 | 13.907 / 18.603 / 11.482 | 4 / 55 / 2 |

All ten insertion and deletion medians improved versus `main`. Isolated Return
insertion p95 was higher at 13.702 versus 13.429 ms. The two candidate misses
were a Return at 18.151 ms (10.807 ms of main-thread CPU) and a deletion after LF
at 35.880 ms (8.465 ms of main-thread CPU). Both are retained in `verify.tsv.gz`.

## Controlled comparisons

A disposable copy of the reviewed PR used three process-start switches. T trims
matching prefixes and suffixes of a nonuniform attribute run. C publishes the
observed edit through `EditorNativeSourceCache`. M merges the SwiftUI observation
with the pending local highlight. Disabling M avoids recording and consuming that
edit. The identifying binding, visible range, fold mode and pending request checks
are unchanged with M enabled. All eight combinations share a single executable.
`none` disables the three changes while keeping the review fixes. P separately
restores the source paragraph style from `main`. It is excluded from the factorial
effects. The flags exist only in the temporary build made by [switches.py](../evidence/2026-12-14-editor-ablation/switches.py).

The first series ran `none TCM C TM TC M T CM PCMT P` then its reverse at launch
loads of 10.39–75.49. Treat it as a busy-host diagnostic. Each cell gives the median
milliseconds through the display call across 48 events. The last column counts
calls taking at least 16 ms among all 240 events per arm.

| Arm | Heading | Letter | Direct LF | Return | Chinese EOF | Pooled | ≥16 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| none | 7.237 | 7.356 | 9.425 | 9.315 | 12.052 | 9.037 | 2 |
| T | 7.379 | 12.102 | 11.709 | 12.955 | 14.001 | 11.799 | 27 |
| C | 6.729 | 7.116 | 9.008 | 8.856 | 10.236 | 8.492 | 3 |
| M | 7.358 | 7.479 | 9.373 | 9.436 | 12.204 | 8.983 | 2 |
| TC | 7.564 | 10.847 | 13.319 | 12.329 | 13.774 | 11.729 | 27 |
| TM | 7.712 | 10.081 | 12.844 | 12.328 | 14.404 | 11.707 | 31 |
| CM | 6.721 | 7.144 | 8.923 | 8.552 | 10.236 | 8.295 | 6 |
| TCM | 7.270 | 10.284 | 9.849 | 12.194 | 13.520 | 10.759 | 21 |
| P | 6.416 | 7.591 | 9.139 | 8.744 | 10.289 | 8.744 | 4 |
| PCMT | 7.654 | 10.312 | 11.538 | 12.338 | 13.898 | 11.461 | 22 |

For each switch, pair arms within each pass while holding the other two switches
constant. Average the eight differences between process medians, enabled minus
disabled, in milliseconds. Negative values indicate faster editing.

| Switch | Heading | Letter | Direct LF | Return | Chinese EOF |
| --- | ---: | ---: | ---: | ---: | ---: |
| Trim | +0.519 | +3.505 | +2.561 | +3.307 | +2.768 |
| Cache | −0.320 | −0.535 | −0.664 | −0.612 | −1.157 |
| Merge | +0.218 | −0.639 | −0.591 | −0.340 | +0.199 |

### Where time went

Trimming slowed 37 of 40 paired scenario medians. With it enabled, 106/960
updates reached 16 ms compared with 13/960 without it. The difference is already
present before the window display call. For a letter, the mean paired delta
was +1.573 ms inside input and +1.511 ms after input through display. The two
stage medians need not sum to the median of the total. The full interval added
only 0.487 million main-thread instructions on average for a letter and dropped
0.009 million for LF. For letters, efficiency cores accounted for most handler
cycles on 105/192 events with trimming and 0/192 without. Across the five inputs
the corresponding counts were 372/960 and 1/960. After the handler, the median
cycles per main-thread CPU nanosecond were 2.69 and 2.91 respectively.

Trimming runs during the later highlight. The timings isolate a cost on the next
paced edit, including slower execution and time off CPU. They do not establish why
macOS chose a core or clock rate. The cache eliminated about eight million
instructions per English edit and 28.7 million at Chinese EOF. M reduced the
representable update count from two to one on every measured edit and saved about
half a million instructions. Its wall-time effect varied. The 20 ms debounce can
cancel a redundant request before parsing even when M is off.

### Control for source line spacing

At launch loads of 7.23–10.07, a separate `P PCM PCMT PCMT PCM P` series held the
source line height constant. Each row contains 240 events. With the cache and
scheduler fixed, reintroducing trimming slowed all five medians.

| Arm | Heading | Letter | Direct LF | Return | Chinese EOF | Pooled | ≥16 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| P | 6.974 | 7.299 | 8.696 | 8.505 | 10.835 | 8.511 | 4 |
| PCM | 5.977 | 6.227 | 8.438 | 8.274 | 8.366 | 7.564 | 3 |
| PCMT | 9.383 | 8.994 | 11.568 | 10.821 | 13.296 | 10.880 | 30 |

### Repeat at ordinary load

A fresh pass in the order `none TCM TM C CM T TC M` ran at 6.61–9.66 load,
120 edits per arm. Trimming slowed 18 of 20 paired medians. It produced 40/480
calls of at least 16 ms versus 5/480, with the handler running mostly on efficiency
cores on 134/480 edits versus 0/480. Each cell is the mean of four paired median
differences in milliseconds. M's effect varied by scenario here too.

| Switch | Heading | Letter | Direct LF | Return | Chinese EOF |
| --- | ---: | ---: | ---: | ---: | ---: |
| Trim | +0.373 | +2.443 | +2.477 | +2.070 | +2.471 |
| Cache | −0.487 | −1.369 | −0.835 | +0.080 | −1.709 |
| Merge | +0.101 | −0.428 | +0.457 | +0.898 | +0.101 |

### Work after the measured keystroke

A separate Release probe observed `NSTextStorage.willProcessEditingNotification`
for attribute-only edits during the 80 ms wait. It read main-thread CPU time and
instructions across that interval. Each row has 48 edits per arm, split evenly
between insertion and deletion, in `PCM PCMT PCMT PCM` order. Launch load was
84.80–92.83. All 480 edits advanced the highlight revision by the end of the wait.
Cells are medians for **whole run / trimmed run** with paragraph style, cache and
scheduling fixed. The wait includes other main-thread activity, so the CPU figures
cannot be attributed exclusively to highlighting.

| Input | Later edited UTF-16 units | Later CPU ms | Immediate instructions, millions | Later instructions, millions |
| --- | ---: | ---: | ---: | ---: |
| Heading | 2689 / 56.5 | 14.42 / 9.85 | 37.98 / 38.09 | 102.36 / 45.28 |
| Letter | 2660.5 / 0.5 | 9.63 / 3.52 | 37.43 / 37.82 | 78.22 / 18.81 |
| Direct LF | 2660.5 / 0.5 | 10.80 / 3.19 | 48.11 / 48.53 | 77.95 / 18.18 |
| Return | 2660.5 / 0.5 | 9.77 / 3.44 | 48.00 / 48.34 | 77.84 / 18.22 |
| Chinese EOF | 1020.5 / 0.5 | 30.92 / 3.29 | 82.20 / 84.94 | 317.60 / 16.73 |

Trimming saved substantial work between edits. The immediate instruction counts
were similar. The restored whole-run behavior trades higher deferred CPU use for
shorter observed input latency at this cadence. This does not establish a gain
in energy efficiency or a win at every input cadence. Run
`python3 deferred.py report trace.tsv.gz` to reproduce this table.

## Workload and reproduction

Use the [evidence directory](../evidence/2026-12-14-editor-ablation/). From the
reviewed checkout, run `bash docs/evidence/2026-12-14-editor-ablation/replay.sh`.
Prepare the pinned preview dependencies first. `CACHED_PACKAGES` can point to an
existing Xcode SourcePackages directory matching `Package.resolved` for an APFS clone.
The runner uses isolated source copies, four Xcode jobs, separate build products,
the same pinned checkouts and `xcrun xctest` with linked arm64 app and test objects.
Only the ablation copy is instrumented inside EditorKit. The other binaries add the
same test source and change only the hosted fixture height to 840 points in PerformanceTests.
The standalone runner excludes app launch, the normal sandbox and hardware event delivery.

Each process hosts a SwiftUI editor with an app-backed session, no line numbers
and an 800 × 840 point AppKit window. It uses the [December 13 workload](2026-12-13-editor-typing.md#workload)
with 1,048,600 English bytes or 1,127,000 Chinese bytes. Each of five sessions
alternates 13 insertions and 13 deletions, excluding the first pair and waiting
80 ms after every edit. Only Return uses a synthetic key event. All other additions
use `insertText`, and deletions call `deleteBackward`. Selection, document version,
representable update progress, initial and final highlighting and final UTF-8 bytes
are checked. One-minute load is sampled at launch. No parallel build or other test
was started by this experiment during measurement.

`handler_ms` ends at the input method return. `update_ms` includes the yield and host
layout. `display_ms` includes the subsequent generation check and window display call.
The main thread counters bracket input and the rest of the display interval separately.
`_ins` counts retired instructions. `_p` and `_e` count performance and efficiency
core cycles on this M1 Pro. Use `python3 analyze.py verify.tsv.gz --actions` inside the
evidence directory for insertions and deletions separately. Replace `verify.tsv.gz`
with `factorial.tsv.gz`, `repeat.tsv.gz`, `pair.tsv.gz` or `style.tsv.gz` to inspect the controlled runs.

## Verification

The [Release XCTest excerpt](../evidence/2026-12-14-editor-ablation/release-tests.txt)
records the six named tests that passed in both `main` and `candidate`. The largest
candidate visible highlight times for Markdown, MDX, end-of-document prose and
end-of-document fenced code were 9.603, 11.252, 29.291 and 27.371 ms, all below
50 ms. Hosted ordinary input, pair insertion and the slowest marked-text update
measured 7.133, 6.066 and 7.830 ms. The unchanged-viewport scheduling check passed
six of six candidate launches.

`make format` ran in a disposable copy. SwiftFormat changed no files. Four unrelated
SwiftLint fixes stayed in that copy. `make lint` passed with 464 warnings. Running
strict SwiftLint against the files changed since the PR head flagged two warnings
in the restored highlight function, also reproduced on `main` (length and complexity).
Strict SwiftLint passed on all 11 Swift files changed by the PR relative to the common
base and differing from current `main`.

`make -k test SHARED_PACKAGE_BUILD=1 XCODE_TEST_TARGETS="PlainsongTests PerformanceTests"`
ran in a source archive with the normal 240-point test window. It exited 2 because
`check-source-boundaries.sh` needed a Git index. PreviewKit (265 tests, 3 skipped),
EditorKit (646, 7 skipped), PlainsongTests (1,264, 14 skipped), PerformanceTests (49,
8 skipped) and the preview frontend (299) all reported zero failures. The tooling
rerun passed with an isolated index loaded from `da472258` and the same source patch.
The remaining lane passed separately with MarkdownCore (477), WorkspaceKit (459,
1 skipped), SyntaxKit (66), WorkspaceCore (35) and both sandbox probes. Together
these eight XCTest bundles reported 3,261 tests, 33 skipped and zero failures
across the original and supplemental runs. See the [test excerpts](../evidence/2026-12-14-editor-ablation/verification.txt).
The test run excluded `PlainsongUITests` after the earlier automation timeout.
No manual hardware Zhuyin or physical screen test was performed.
