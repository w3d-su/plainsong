# Continuous input after reducing highlight invalidation

- Measured on December 12, 2026 on an M1 Pro running macOS 27.0 (26A428), Xcode 27.0
  (27A5194q), arm64 Release with `ENABLE_TESTABILITY=YES`.
- Mainline base `109a5f0d16fb79661f11a60bd222cdedbbbf4d80`. The comparison uses the same
  local P2 integration as the [previous measurements](2026-12-12-layout-spikes.md).
  A is P2 at tree `d1a8765ca597edc30b5ede3c8137f56e6d9e1222`. B includes the highlight
  optimization at `48ff510adf2700124924a1922d2a7547ab641986`. D adds incremental source
  publication at `9ef6208ab31ce9d70d0989e93791bf35353838c1`. The corresponding standalone
  mainline code tree is `58a91222718df4296a183dc452a5ee0d39b95fd7` before a comment update.
  A discarded prototype C never enters the final comparisons.
- The [typing gate](../release-performance.md) remains open. The repeated hosted diagnostic
  still exceeded 16 ms. No physical keyboard event or actual pixel presentation was timed.

## Diagnosis

The previous highlight change cut deferred layout after typing. It left a full native
copy of the text storage in the main-thread publication path. That copy already existed
in A. In the 840 pt key event comparison the immediate update took 51.39 million main-thread
instructions in A and 51.86 million in B. Across the subsequent wait and display work as
well, the respective medians were 215.23 and 104.95 million. There is no corresponding
increase in the instruction count that could explain the observed delay by itself.

The slower B invocations had lower throughput and more time off CPU. For the ten tall-window
updates at or above 16 ms the median was 52.10 million instructions at 3.07 million per
main-thread CPU millisecond. The 38 faster updates took 51.75 million at 6.73 million per
CPU millisecond. Median wall time minus main-thread CPU time was 4.55 versus 0.96 ms.
All ten slower updates spent a majority of cycles on the efficiency cores, as did eight
of the 38 faster ones. These counters do not say why macOS selected a core.

Separate samples of the main thread in B located time in the text copy, viewport layout,
fragment drawing and the system cursor-hiding call during `keyDown`. Of 380 samples from
22 tall-window keys after the first in each process, 22 included the native copy, 44
viewport layout, 32 fragment drawing and 68 the cursor call. Samples can overlap. These
counts cannot assign a duration or an individual outlier to any of those calls.

## Change

`EditorNativeSourceCache` retains the previous native string for the same `NSTextStorage`.
After one processed character edit, it reads the replacement from the actual edited range
and uses the length delta to find the preceding range. Both ends must be exact Swift
character boundaries. The inserted UTF-16 must round-trip literally. Attribute-only
changes leave the pending edit intact. Multiple notifications, reads during an unfinished
change, an oversized range or a switch of storage use a fresh native copy. A failed
conversion still publishes the original bridged string. There is no modification to
highlight timing, input dispatch, undo, selection handling or scheduling priority.

A copy-on-write allocation can still move the entire native buffer. Locating a UTF-16
offset in Unicode text can also be expensive. A single very long paragraph can get an
edited range covering the entire document. The optimization saves repeated extraction
and conversion for small local edits without assuming constant-time publication.

## Procedure

The local evidence package contains `replay.sh`, `Suite.swift` and `results.py`. Run
`bash replay.sh` from a checkout with the base commit to assemble the three variants,
build the PerformanceTests scheme with `xcodebuild build-for-testing` and execute
`test-without-building` with parallel testing disabled. The same test executable hash
was verified for all arms. A main-actor test hosts the public editor with a real app
session. It waits for the initial highlight and 85 ms. Each edit measures the operation,
a yield for the scheduled update and `layoutSubtreeIfNeeded`. The coordinator generation,
document revision and final content are checked. Counters bracket the handler, the rest
of the first update and the subsequent wait. A majority on efficiency cores means more
cycles at level 1 than level 0. The direct insertion series omits counters. There is no
stack sampling in any timed comparison below.

The document has 18,725 copies of `An ordinary paragraph with enough words to fill a line.`
followed by LF (1,048,600 bytes in total). Keyboard events alternate Space and Backspace
after an extra leading `#`, or Return and Backspace in the sixth paragraph. Direct input
toggles `# ` at offset zero, inserts and removes a letter or newline, or types after a
Unicode heading above `Fixtures/large-1mb.md`. Windows are 800 pt wide. Each row includes
four processes per build with 12 edits and an 80 ms wait after each update. The paced
case instead targets 90 ms between key starts with 18 edits per process. The observed
median gap was 91.08 to 91.12 ms. It starts a fresh process with the tall case and includes
all four cold first keys per version. All 216 paced keys got a new highlight revision.

Order was `BDAADBABDDBA` for key events and pacing, `ABDDBABDAADB` for direct input.
One-minute load readings ranged from 67.50 to 80.15, 39.40 to 44.99 and 40.12 to 69.13
respectively. This is a busy-machine comparison. It cannot establish release compliance.

## Results

Cells give median milliseconds through the public update and count at or above 16 ms.

| Input | Keys per build | A | B | D |
| --- | ---: | ---: | ---: | ---: |
| Space and Backspace, 840 pt | 48 | 7.189 / 3 | 10.103 / 10 | 8.170 / 9 |
| Space and Backspace, 240 pt | 48 | 13.692 / 15 | 13.136 / 14 | 12.033 / 12 |
| Return and Backspace, 240 pt | 48 | 10.097 / 13 | 11.242 / 8 | 12.705 / 9 |
| Paced Space and Backspace, 840 pt | 72 | 10.605 / 12 | 13.555 / 28 | 12.109 / 25 |
| Direct heading, 840 pt | 48 | 7.615 / 0 | 8.930 / 10 | 8.820 / 12 |
| Direct heading, 240 pt | 48 | 12.507 / 8 | 11.946 / 5 | 10.711 / 0 |
| Direct newline, 240 pt | 48 | 9.693 / 5 | 10.039 / 3 | 10.990 / 7 |
| Direct letter, 240 pt | 48 | 10.251 / 2 | 9.886 / 3 | 10.175 / 3 |
| Direct mixed, 240 pt | 48 | 6.623 / 0 | 7.142 / 0 | 6.277 / 0 |

The 840 pt handler fell from 13.60 to 5.46 million instructions between B and D.
The following update stayed close to 38.4 million. Median total instructions through
the first update fell to 43.94 million. On D's nine slow tall updates the median CPU
time after the handler was 13.14 ms. In the paced test, efficiency cores accounted for
a majority on 19 of D's 25 misses. Other delays remain. The direct tall and newline
cases show why a reduction in instructions alone does not establish a latency win.

The existing four input and highlighting budget cases passed twice per B and D build
in `BDDB` order. The largest D marked-text value was 5.44 ms and the largest measured
visible highlight was 31.419 ms. Those checks cover different operations from the table.

## Verification

Five new EditorKit tests cover native typing, exact Unicode publication through attribute
changes, a storage switch and separate notifications, batched edits and long paragraphs,
and a deletion inside an emoji. The original prototype erroneously kept the whole emoji
after its high surrogate had been deleted. Requiring exact boundaries before splicing
fixes the case. A seeded native comparison against the full conversion checked 9,108
batches and intermediate values plus 387 additional boundary and storage-switch cases.

The P2 run of `make -k test` with shared package builds and the same 347 hosted tests
as the preceding investigation produced 2,424 native passes, 29 skips and one failure.
It also passed all 414 frontend tests, 135 tooling checks and the sandbox checks.
The failing Debug 1 MB Markdown highlight case took 22.375, 61.890 and 48.595 ms
against a 50 ms bound. Its timer wraps the highlight service, applying the result and
display in a standalone text view. There is no source-publication coordinator installed
in that probe. The release comparisons above passed the same named test. No time limit
or warm-up was changed. This run did not execute PlainsongUITests.
The standalone mainline build passed 630 EditorKit tests with seven skips. Both the
integration and standalone builds passed all five new tests and the two highlight
invalidation tests. Formatting and strict SwiftLint passed on the six related files.

Three isolated `test-without-building` retries of the failed Debug case produced
Markdown maxima of 17.065, 96.572 and 20.253 ms. A separate `BDDBDBBD` comparison
used copies of both existing Debug builds. One of four invocations failed on each
build. B exceeded the bound on MDX (107.273 ms) and D on Markdown (129.367 ms).
Median Markdown times were 17.944 and 17.799 ms over 12 samples per build. These
results retain the original failure. They cannot establish the cause of the outliers.

A later high-load Release rerun of that single highlight test used `ABDDBABDAADB`.
Load readings were 115.44 to 128.91. The Markdown medians across 12 samples were 10.072,
12.778 and 15.822 ms for A, B and D. Their maxima were 192.694, 68.168 and 142.612 ms.
One, two and three invocations out of four failed respectively. All MDX samples were
below 50 ms. The earlier four-case pass and this isolated failure series are both part
of the record. The busy-machine evidence does not certify the highlight gate.

## Rejected viewport experiment

A test-only viewport delegate forwarded the existing rendering callbacks and counted
their invocations. Four runs per setting compared the standard prefetch band with one
limited to 32 pt above and below the visible area. At 840 pt the median number of
surface configurations until the first update fell from 158 to 110. Median update work
fell from 51.82 to 41.22 million instructions and the number at or above 16 ms fell
from 29/48 to 20/48. Both arms in this pair had a replacement delegate. Neither is
the shipping path.

A second interleaved comparison added unmodified D as a control. Load was 88.83 to
115.44. D, forwarded standard bounds and forwarded smaller bounds respectively took
10.038, 19.944 and 19.344 ms, with 10, 27 and 30 misses in 48 edits. The update portion
in D took 38.61 million instructions, less than either delegate path. The forwarded
variants shifted work into the first update and the data do not support adopting the
smaller viewport in the editor. No viewport or scrolling change is included.
