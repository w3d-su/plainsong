# Return and Backspace during Mac HTML and PDF export

Measured on December 15, 2026 on an eight-core Apple M1 Pro, macOS 27.0
(26A428), Xcode 27.0 (27A5194q), arm64 Release with testability. Baseline
`c8eda469a28c9f457c3e6eb58aaa18e139c6b727` and the candidate use the same
hosted test. `cmp` verified identical `PerformanceTests` executables in the
two saved products. The candidate changes only the Mac HTML and PDF command adapters
and PreviewKit's placeholder count. Neither build includes the editor changes
from PR 384. The [typing gate](../release-performance.md) remains open.

## Release comparison

Both eight-launch comparisons showed lower main-thread CPU for HTML and
PDF and shorter HTML input delays. **PDF input remains sensitive to the
run.** Its worst delay grew in the first comparison and fell in the
[lower-load replay](#lower-load-replay). HTML still had events at or
above 16 ms in both comparisons. The physical typing gate remains open.

### Initial run

Eight fresh processes ran in the order baseline, candidate, candidate,
baseline, candidate, baseline, baseline, candidate. All eight completed.
The one-minute load at probe entry ranged from 54.46 to 255.44 and other
compilation overlapped part of the series. The sample includes every
launch. There are just four processes per build, with correlated events
within each process. Even idle input had a longer tail on the candidate.
The comparison cannot isolate a small change in wall time from system load.

### Export without input

Values are medians in ms across four launches per build, excluding the
initial HTML warm-up. Main CPU sums the main thread's wake-to-sleep
intervals across the operation. Peak CPU and peak wall are independent
maxima per launch among recorded intervals of at least 2 ms wall. The last
column runs from the prepared callback to completion. Moving work before
that callback changes the interval, so the full-operation counters matter.

| Export | Build | Total wall | Main CPU | Peak CPU | Peak wall | Prepared to finish |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| HTML | Baseline | 2240.934 | 282.433 | 152.911 | 174.292 | 166.837 |
| HTML | Candidate | 2211.692 | 146.651 | 27.794 | 46.343 | 5.300 |
| PDF | Baseline | 1391.718 | 100.749 | 31.030 | 50.921 | 33.296 |
| PDF | Candidate | 1372.425 | 71.974 | 28.281 | 40.360 | 3.657 |

All four candidate runs spent less total main-thread CPU than any baseline
run for the same product. The largest HTML CPU interval fell from
152.159–154.829 ms to 26.382–31.154 ms. The PDF peak ranges overlap.
These measurements exclude WebKit helper CPU and work on other threads.
They do not establish an overall export speedup.

### Scheduled input

Each row pools deadlines across the four processes. Wait measures deadline
to handler start. Total measures deadline through `displayIfNeeded()` return.
All durations are ms, with nearest-rank p95. Backspaces are a subset of
the corresponding Return and Backspace row. Idle includes the first pair.

| Workload | Build | Events | Wait p95 | Wait max | Total median | Total p95 | Total max | Total ≥16 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Idle | Baseline | 128 | 2.944 | 47.920 | 14.313 | 22.514 | 127.357 | 41 |
| Idle | Candidate | 128 | 6.303 | 143.619 | 13.972 | 28.928 | 221.833 | 37 |
| HTML | Baseline | 115 | 62.983 | 133.939 | 7.920 | 74.011 | 157.190 | 15 |
| HTML | Candidate | 104 | 10.080 | 23.369 | 7.821 | 21.839 | 32.894 | 7 |
| HTML Backspace | Baseline | 56 | 62.983 | 92.645 | 7.826 | 95.802 | 157.190 | 8 |
| HTML Backspace | Candidate | 50 | 5.801 | 15.653 | 7.123 | 12.290 | 21.839 | 1 |
| PDF | Baseline | 77 | 10.725 | 18.385 | 7.976 | 17.913 | 25.656 | 5 |
| PDF | Candidate | 76 | 32.184 | 102.173 | 7.371 | 38.686 | 114.427 | 7 |
| PDF Backspace | Baseline | 38 | 17.224 | 18.385 | 8.399 | 24.099 | 25.656 | 3 |
| PDF Backspace | Candidate | 37 | 11.181 | 35.125 | 6.633 | 18.335 | 38.686 | 2 |

In every baseline HTML run, two late events overlapped the final interval
from the prepared callback through completion. No late candidate event
overlapped that interval. The longest baseline Backspace in launch 4
began 1.745 ms late. Its handler took 1.156 ms, yet the hosted update
returned 155.434 ms after measurement began. The main thread used
150.099 ms of CPU through display while export finished. In launch 1
a Backspace instead waited 90.606 ms before a 1.142 ms handler. Tracking
only handler time would miss both stalls.

### PDF tail by launch

Each row shows the slowest PDF event by total time in one process. Key
indices are zero-based. Deadline, send, ready and finish are timestamps
relative to the operation start. Key wall and CPU cover the interval from
handler start through display, excluding the wait. Ready follows PDF
capture. Load is sampled at probe entry. All times are ms.

| Launch | Build | Load | Key | Deadline | Wait | Key wall | Key CPU | Total | Send | Ready | Finish |
| ---: | --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Baseline | 255.44 | Backspace 17 | 1400 | 17.224 | 6.875 | 4.062 | 24.099 | 193.524 | 1379.594 | 1416.922 |
| 2 | Candidate | 179.84 | Return 2 | 200 | 102.173 | 12.254 | 6.479 | 114.427 | 474.832 | 1731.641 | 1736.468 |
| 3 | Candidate | 153.07 | Return 0 | 40 | 10.420 | 6.454 | 5.135 | 16.874 | 185.567 | 1276.800 | 1280.039 |
| 4 | Baseline | 133.47 | Return 6 | 520 | 2.206 | 8.706 | 4.268 | 10.912 | 243.723 | 1430.779 | 1462.949 |
| 5 | Candidate | 81.80 | Return 0 | 40 | 32.184 | 11.750 | 8.261 | 43.934 | 350.883 | 1534.040 | 1537.849 |
| 6 | Baseline | 63.46 | Return 0 | 40 | 10.725 | 4.731 | 4.559 | 15.456 | 250.812 | 1507.864 | 1541.872 |
| 7 | Baseline | 54.46 | Backspace 21 | 1720 | 18.385 | 7.271 | 6.543 | 25.656 | 337.724 | 1706.713 | 1737.846 |
| 8 | Candidate | 57.25 | Backspace 3 | 280 | 1.233 | 13.174 | 5.344 | 14.408 | 304.865 | 1520.144 | 1524.436 |

In launch 2, Return began at 302.173 ms, spent 1.886 ms in the handler
and finished the display call at 314.427 ms. The following Backspace
was due at 280 ms and waited 35.125 ms. Both ran inside a run-loop
interval spanning approximately 207.812–318.929 ms with 111.118 ms wall
and 10.900 ms main-thread CPU. The interval includes both keys and starts
after the Return deadline. Its CPU cannot be assigned to the wait alone.
The gap is consistent with waiting or preemption. These counters cannot
identify the blocking call, scheduler decision or timer behavior.

All seven late candidate PDF events finished before render dispatch, well
before this export could call `prepareFileExport`. The two late baseline
Backspaces at completion in launches 1 and 7 became eligible during the
final interval and started after the file operation finished. Across all
PDF events, median key CPU was 5.189 vs 5.202 ms. Handler start through
display p95 was 11.701 vs 11.750 ms. The larger change was in the wait.

As a post hoc check, the same first two deadlines in every launch preceded
render dispatch. Median wait across those eight events per build rose from
2.415 to 8.618 ms. Launch 5 also had a slow first Return, so launch 2
alone does not explain the early delays. Among deadlines at or after
dispatch, 2/65 baseline and 0/60 candidate events reached 16 ms. Dispatch
time and the number of eligible events vary, so this split cannot establish
a benefit for the entire PDF command. The phase timing rules out direct
overlap with this operation's new preparation, but leaves prior activity,
startup work, load and an indirect regression unresolved. A quieter
counterbalanced run with PDF first and a trace of the pre-dispatch interval
would help distinguish them.

## Lower-load replay

The standalone script completed all eight launches in the same order with
the same workloads. One-minute load at entry ranged from 8.98 to 12.97.
`cmp` confirmed identical test executables. Each row reports
median main-thread CPU without input and deadline-to-display timings with
input, in ms. Each group again contains four processes.

| Product | Build | Main CPU | Events | Total p95 | Total max | Total ≥16 | Backspace p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| HTML | Baseline | 264.647 | 96 | 51.443 | 128.318 | 10 | 77.827 |
| HTML | Candidate | 120.477 | 92 | 15.078 | 68.072 | 4 | 13.641 |
| PDF | Baseline | 87.464 | 60 | 13.972 | 18.477 | 1 | 6.832 |
| PDF | Candidate | 60.561 | 58 | 7.412 | 9.998 | 0 | 7.236 |

All four late candidate HTML events fell between dispatch and the prepared
callback. The slowest was Return 14 in launch 5, with 61.860 ms of wait
and 6.212 ms through display after the handler began. Six late baseline
events overlapped finalization. PDF had no late candidate events in this
replay, though Backspace p95 rose by 0.404 ms. The earlier 114.427 ms
outlier did not recur. Workload order was unchanged, so the contribution
of previous exports and system load remains uncertain.

## Where the main thread was busy

One exploratory Release launch timed three synchronous steps in the real
command using `CLOCK_THREAD_CPUTIME_ID` around `Data(html.utf8)`, the writer and
`export.omittedImageCount`. These are main-thread CPU milliseconds for one
successful export per row. The pilot included additional instrumentation
and is excluded from the comparison.

| Product | Input | HTML encoding | Write | Count after write |
| --- | --- | ---: | ---: | ---: |
| HTML | None after warm-up | 8.847 | 3.707 | 138.234 |
| HTML | Return and Backspace | 9.196 | 4.044 | 151.542 |
| PDF | None | — | 1.634 | 28.712 |
| PDF | Return and Backspace | — | 1.644 | 29.571 |

`String.withUTF8` could materialize another UTF-8 buffer from a bridged
WebKit string after the write. The HTML writer already needed those bytes.
The candidate scans the exact bytes it will write. PDF counts in contiguous
UTF-8 storage when available and otherwise uses a temporary `Data` buffer.
Both paths run preparation in a nonisolated async function on this Swift 6.0
target. The command checks the snapshot again on return, before PDF capture
or HTML commit. The last check and one-shot write still run together on
the main actor. Failed or superseded writes may now pay for preparation
without publishing a success notice. Print still uses its existing path.

The candidate's arm64 Release `PreviewKit.o` calls `swift_task_switch`
with a zero executor before entering the preparation body. For a separate
thread check, I compiled `ExportBridgeMessages.swift` and a copy of
`PreviewHTMLExportResult+Omissions.swift` with `swiftc -swift-version 6 -O
-whole-module-optimization`. I sampled `pthread_main_np()` in the
`@MainActor` caller, on entry to preparation, inside the scan, and after
`await`. All four combinations of native or bridged input and HTML or PDF
returned `1, 0, 0, 1`. The probes are absent from the measured binaries.
This checks executor behavior on the tested toolchain only.

## Workload and interpretation

The hosted test uses two 800 × 240 editors with separate `AppState` instances.
Typing in the exporting document would invalidate the snapshot and prevent
measurement of a successful write. A test chooser supplies the destination.
The offscreen render, WebKit serialization, PDF capture and file write run to
completion. The test checks the omission count, nonempty file, session
versions, final text and caret. It cancels scheduled autosave, statistics
and workspace completion work in the typing fixture after each event.

Each process first measures 32 idle events, warms HTML once, then runs
HTML alone, HTML with input, PDF alone and PDF with input. HTML uses
`Fixtures/large-1mb.md` (1,048,962 bytes, 1,274 missing images). PDF uses
the same file up to `## Section 00161` (132,076 bytes, 160 missing images).
Every HTML output was 3,941,828 bytes and every PDF was 847,850 bytes.
Matching lengths and omission counts do not establish byte-for-byte parity.
An exploratory full-size PDF run was interrupted after more than two minutes
under load. These PDF results cover only the shorter document.

The other editor contains 18,725 copies of a 56-byte English paragraph
(1,048,600 bytes). Starting at UTF-16 offset 284, a Return `keyDown` alternates
with `deleteBackward(nil)`. Deadlines start at 40 ms and repeat every 80 ms.
The test completes at least 16 pairs and keeps typing until export finishes.
The analysis includes every deadline before the completion callback, even if
an event could only begin after completion. This avoids losing keys delayed
by the last synchronous write. Export duration changes the sample count.

Start delay measures time from the deadline until the main actor resumes.
It includes timer and scheduling noise, application work and any backlog
from the preceding key. Time
through display adds the native handler, a yield, the hosted SwiftUI update
and layout, and `displayIfNeeded()`. It excludes hardware input, actual pixel
presentation and IME composition. The strict 16 ms counts are diagnostic.
This experiment cannot certify the physical gate or replace the
[E9 acceptance procedure](2026-11-28-export-e9-typing-rerun.md). It leaves the
[PDF first-keystroke exception](../decisions/2026-11-28-export-e9-typing-owner-acceptance.md)
unchanged.

## The two PR 384 outliers

In `0a4d2271ab604b136a9e7907aaab41e369f74fdc`, the paired comparison has
48 candidate Backspaces following Return. Both events reaching 16 ms occurred
in launch 3, with a one-minute load of 40.25. The original run had no export.
Times below are milliseconds from the existing counters.

| Index | Handler | Handler end to update | Update end to display return | Total | Main CPU | Wall less CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 17 | 0.997 | 23.210 | 0.010 | 24.217 | 10.171 | 14.046 |
| 19 | 0.932 | 17.223 | 0.051 | 18.206 | 9.899 | 8.307 |

The other 46 had median handler 0.970, total 8.794 and CPU 8.778 ms.
The long interval spans the yield and hosted update. Most of the extra wall
time accrued without main-thread CPU. Both samples also recorded efficiency-core
cycles after the handler, unlike the other ten deletions in that launch.
The counters cannot distinguish waiting from preemption, identify the
specific work in the yield or establish a migration cause. The new probe
exercises the sequence with a different viewport and fixed deadlines.
There is no evidence here that export caused or fixed either historical miss.

```sh
git show 0a4d2271:docs/evidence/2026-12-14-editor-ablation/pair.tsv.gz |
  gzip -dc | awk 'NR == 1 || ($2 == "candidate" && $4 == "return" && $5 == "delete")'
```

## Reproduction

Run from the repository root on macOS with Xcode, XcodeGen, Python 3 and
an APFS build directory. The [replay script](../evidence/2026-12-15-export-input/replay.sh)
assembles a disposable baseline from Git, adds the shared test, then overlays
the three production files for the candidate. It reuses one Derived Data
directory and clones each Release product before alternating launches.
The first run used separate build and launch commands in the worktree.
The lower-load replay used the standalone script from start to finish.
Its [second archive](../evidence/2026-12-15-export-input/quiet-samples.txt.gz)
contains 768 key rows, 40 exports and 727 run-loop intervals. Rebuilding
the archive from the eight logs reproduced both the bytes and the summary.

The archived rows in [samples.txt.gz](../evidence/2026-12-15-export-input/samples.txt.gz)
come from the `EXPORT_INPUT` log lines with a launch number and build label
in place of the prefix. The archive contains 770 key rows, including keys
scheduled after export, 40 exports and 1,030 run-loop intervals. A system
message shared a line with PDF key 19 in launch 6. Extracting from the
marker preserved its complete record. Recreating the archive from the
eight logs produced identical bytes and summary output.

`key` records the zero-based position, start delay,
handler wall and CPU, update wall, display wall and total CPU. `export`
records inspection, send, render completion, prepared callback and operation
completion times, main CPU, omission count, file bytes and one-minute load.
`slice` records start, wall and CPU for run-loop intervals of at least 2 ms.
All times use milliseconds. The monitor starts just before the operation
clock. Send and render completion use system uptime sampled alongside that
clock. Treat cross-clock alignment as approximate. Only arms without input
use the aggregate CPU field because input arms can finish the last pair
after the export. The summary splits PDF deadlines around render dispatch.
For the separate list of late events it uses the end of the display call
to identify those wholly before dispatch or overlapping finalization.

```sh
evidence=docs/evidence/2026-12-15-export-input
python3 "$evidence/summarize.py"
python3 "$evidence/summarize.py" --samples "$evidence/quiet-samples.txt.gz"
bash "$evidence/replay.sh"
git diff --binary --full-index c8eda469 -- App Packages/PreviewKit/Sources | shasum -a 256
shasum -a 256 PerformanceTests/AppBackedEditorPerformanceTests+ExportInput.swift
```

The production diff SHA-256 is
`da695f1da7d5dd932b653c14b98ce2980807f5ef19bef2fc5917d951cf867900`.
The test SHA-256 is
`9d6f7cf74c5dd51994fb7cfd5aed747c7b922c9a61882a7510763f4e98b43eaf`.
The initial archive SHA-256 is
`8d958eb56ac9aa69591bd8097917b351e5b539d4a24478fc5e1c4b3694632be0`.
The replay archive SHA-256 is
`48a078b4793c0ff2f56404d04b206cfb3cf8b79406f5ba453ce2e4881e324078`.

## Functional checks

The Debug `PlainsongTests` run passed all 35 `ExportHTMLCommandAppTests`
and 12 `ExportPDFCommandAppTests`. Release `PreviewKitTests` passed all
three `ExportHTMLOmissionCountTests`. The focused cases cover Unicode HTML,
embedded and missing images, both file types, an edited then restored
source revision, failed renders and native and bridged strings with 8,192
placeholders. The performance test's correctness assertions passed in
every process. The timing diagnostics have no pass threshold in XCTest.
