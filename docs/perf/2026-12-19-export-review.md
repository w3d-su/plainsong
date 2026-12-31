# File export while typing after the #396 review

On December 19, 2026 I tested `ca95c8b4f8eb35a1b951edc8231a1ddff96b4629`
against the reviewed base `0ee9e8bbf159c502a4d6d74e43a90e3c43b163d8`
on an eight-core Apple M1 Pro with 16 GiB of RAM, macOS 27.0 and
Xcode 27A5194q. The [original report](2026-12-15-pdf-export-input.md)
measures `c07be773`. That version moved the first WebKit startup cost to the
following HTML command. The [revised design](../decisions/2026-12-16-export-renderer-boundaries.md)
runs each file export in a fresh helper after destination approval. Print
still creates its controller in the editor.

**The PDF-to-HTML startup regression did not recur in the five
completed series.** With the 1 MB fixture the revised PDF path also
reduced the sustained p95 on matched deadlines in all three comparisons.
HTML took 0.41–0.52 seconds longer to finish. Keep the release gate open.
The measurements include late inputs, and the same-document E9 test
lacks sustained samples after cancellation.

## Procedure

I used the [pinned replay](../evidence/2026-12-15-pdf-export-input/README.md)
from the repository root. Both arms use the same 38 test source files and
arm64 Release settings. The harness checks the render revision, the
expected image omission count and the typed editor's text, selection
and revision. Each series uses eight new processes in ABBA BAAB
order. A denotes the base, B denotes the candidate. Each process runs paced
and idle edits, PDF with and without edits, then HTML with and without
edits. The full fixture is `Fixtures/large-1mb.md` (1,048,962 bytes).
Short PDF uses its first 132,076 bytes. HTML always uses the full fixture.

The first Return is due at 40 ms and Backspace at 120 ms. Pairs repeat
every 160 ms. Active inputs have a deadline before the export finishes.
Due-to-display includes queueing through the hosted view's display update.
Start-to-display excludes queueing. In the tables, Due and Start
refer to these two intervals. Neither captures physical keystroke
arrival, compositor presentation or scan-out. [Release acceptance](../release-performance.md)
requires physical keystroke to screen below 16 ms.

I report all active deadlines, including the first pair, and the sustained
subset separately. The latter drops the first Return and Backspace, then
matches each remaining deadline before the earlier of the two finishes
in adjacent launches (1–2, 3–4, 5–6, 7–8). It has the same number of
keystrokes in each arm. This keeps a slower export's extra tail out of
the comparison without dropping it from the full report. Both summaries
use nearest-rank p95 and count every update taking at least 16 ms.

As a check, applying this rule to the [original full replay](../evidence/2026-12-15-pdf-export-input/full/samples.txt.gz)
gives 1,404 sustained PDF inputs per arm. Start-to-display p95 rose from
17.086 to 17.378 ms (116 to 141 late). Due-to-display p95 fell from 19.945
to 18.986 ms (316 to 297 late). A faster first pair alone does not resolve
the sustained-input question.

In the tables, Original uses `0ee9e8bb` and Integrated uses `7746177f`
with and without the PR. Each link opens the corresponding summary.
The [evidence directory](../evidence/2026-12-19-export-review/README.md)
also includes matched per-pair statistics and raw timing records.

## Release results

The five complete series contain 8,444 inputs from 40 fresh app launches and 160 successful exports.
All pre-launch loads were at most 14. The test samples load again inside
the running app. Both arms produced the same byte counts and expected
omissions within each series. File sizes varied between series, so compare
the two arms within each row. Equal sizes alone do not establish identical
contents.

| Comparison | Inputs | Pre-launch load | In-app entry load | PDF bytes | HTML bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Original short](../evidence/2026-12-19-export-review/base-short/summary.tsv) | 960 | 10.58–13.11 | 10.60–13.11 | 847,850 | 3,941,828 |
| [Original 1 MB](../evidence/2026-12-19-export-review/base-full/summary.tsv) | 2,076 | 7.96–13.74 | 8.20–14.52 | 6,634,523 | 3,941,827 |
| [Integrated short](../evidence/2026-12-19-export-review/merged-short/summary.tsv) | 960 | 9.26–11.61 | 9.26–12.83 | 847,850 | 3,941,828 |
| [Integrated 1 MB](../evidence/2026-12-19-export-review/merged-full/summary.tsv) | 2,428 | 9.38–13.97 | 9.38–18.21 | 6,588,806 | 3,941,828 |
| [Integrated 1 MB repeat](../evidence/2026-12-19-export-review/merged-full-repeat/summary.tsv) | 2,020 | 6.93–11.92 | 6.78–12.17 | 6,634,523 | 3,941,827 |

Arrows run from baseline to candidate. The first pair is the first Return
and Backspace in each of four launches per arm. Times are in milliseconds
except the median export duration with typing, which is in seconds.

### PDF

| All active keys | First pair ≥16 / 8 | Due p95 | Due ≥16 / total | Start p95 | Export (s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original short | 8 → 1 | 135.475 → 8.776 | 10/79 → 1/84 | 58.722 → 7.976 | 1.545 → 1.696 |
| Original 1 MB | 8 → 0 | 19.873 → 8.253 | 178/958 → 2/409 | 16.97 → 6.554 | 18.968 → 8.015 |
| Integrated short | 8 → 0 | 117.964 → 9.74 | 9/77 → 1/83 | 45.318 → 6.294 | 1.544 → 1.650 |
| Integrated 1 MB | 8 → 1 | 17.866 → 7.968 | 111/1305 → 2/411 | 15.551 → 6.748 | 24.410 → 8.124 |
| Integrated 1 MB repeat | 8 → 1 | 17.539 → 7.247 | 79/911 → 1/396 | 15.124 → 5.542 | 18.261 → 7.947 |

| Shared sustained keys | Keys per arm | Start p95 | Start ≥16 | Due p95 | Due ≥16 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original short | 70 | 7.428 → 7.976 | 0 → 0 | 8.027 → 8.776 | 1 → 0 |
| Original 1 MB | 401 | 16.054 → 6.513 | 22 → 0 | 17.978 → 8.236 | 47 → 2 |
| Integrated short | 69 | 7.372 → 6.294 | 1 → 0 | 9.126 → 9.74 | 1 → 1 |
| Integrated 1 MB | 403 | 14.781 → 6.739 | 13 → 1 | 16.627 → 7.943 | 25 → 1 |
| Integrated 1 MB repeat | 388 | 15.124 → 5.409 | 14 → 0 | 16.668 → 7.137 | 25 → 0 |

### HTML immediately after PDF

| All active keys | First pair ≥16 / 8 | Due p95 | Due ≥16 / total | Start p95 | Export (s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original short | 3 → 1 | 35.434 → 9.563 | 11/92 → 1/112 | 13.72 → 8.652 | 1.835 → 2.261 |
| Original 1 MB | 3 → 0 | 38.103 → 9.372 | 12/97 → 0/121 | 12.779 → 7.351 | 1.962 → 2.479 |
| Integrated short | 3 → 0 | 39.547 → 9.092 | 12/94 → 1/114 | 10.928 → 8.042 | 1.852 → 2.270 |
| Integrated 1 MB | 4 → 2 | 34.425 → 12.291 | 10/96 → 4/118 | 9.564 → 11.424 | 1.910 → 2.321 |
| Integrated 1 MB repeat | 0 → 0 | 31.511 → 7.603 | 9/97 → 0/118 | 10.105 → 5.845 | 1.953 → 2.426 |

| Shared sustained keys | Keys per arm | Start p95 | Start ≥16 | Due p95 | Due ≥16 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original short | 84 | 9.044 → 8.327 | 2 → 0 | 35.434 → 8.994 | 8 → 0 |
| Original 1 MB | 89 | 10.087 → 7.351 | 1 → 0 | 38.103 → 8.462 | 9 → 0 |
| Integrated short | 86 | 10.928 → 6.432 | 3 → 0 | 39.547 → 7.566 | 9 → 0 |
| Integrated 1 MB | 88 | 8.442 → 7.418 | 0 → 0 | 22.811 → 8.359 | 6 → 0 |
| Integrated 1 MB repeat | 89 | 9.801 → 5.653 | 2 → 0 | 31.511 → 7.599 | 9 → 0 |

Idle due-to-display p95 ranged from 16.214 to 19.783 ms. The absolute screen-latency gate remains open.

### Interpretation

- The PDF first pair took at least 16 ms on 40/40 baseline inputs and 3/40
  candidate inputs. For HTML immediately afterward it went from 13/40
  to 3/40. The candidate's all-active HTML due-to-display p95 was
  7.603–12.291 ms across the five comparisons.
- For 1 MB PDF, the sustained start-to-display p95 fell in all 12
  adjacent launch pairs. The median completion with typing fell from
  18.26–24.41 s to 7.95–8.12 s. The candidate includes both process
  isolation and the page painting change. This experiment cannot
  attribute the gain to either one alone.
- Short PDF took 0.11–0.15 s longer. Its matched due-to-display p95
  increased by 0.749 ms on the original base and 0.614 ms on the newer
  base. The matched count at or over 16 ms fell from one to zero and
  stayed at one, respectively. On the first integrated 1 MB run,
  all-active HTML start-to-display p95 increased from 9.564 to 11.424 ms.
  Its matched p95 decreased, as did both measures on the repeat.
- I repeated the integrated 1 MB comparison after the first baseline
  entered the test at load 18.21 despite a pre-launch load below 14.
  Both complete runs are retained. The repeat entered at 6.78–12.17.
  This is an eight-core machine. Admission limits reduce contention but
  do not guarantee a quiet host. Four pairs per series are too few to
  rule out small regressions.

## Editing the exported source

The unmodified E9 opt-in test edits the same 1 MB source that it exports.
I ran `PLAINSONG_MAX_LOAD=14 Scripts/run-export-html-e9.sh --typing Release`
with the shared Xcode lock and 16 rounds per product. Admission load was
8.44. The [receipt](../evidence/2026-12-19-export-review/same-document.json)
and [samples](../evidence/2026-12-19-export-review/same-document.log.gz)
record exit 65. **G0 passed and G1 and G2 failed** on both products.

| Product | Cancelled without writing | First key handler p95 | First key start to operation end | Round load |
| --- | ---: | ---: | ---: | ---: |
| HTML | 16/16 | 6.576 ms | 5.09–14.58 ms | 9.76–14.85 |
| PDF | 16/16 | 9.053 ms | 6.83–14.71 ms | 6.55–9.27 |

Each first edit left the export unchanged during synchronous insertion,
then the revision observer stopped the stale transfer. Every round had
exactly one key during export. E9 requires at least four rounds with
samples from the eleventh key onward. With zero such rounds, neither
the sustained isolation comparison nor the budget can pass. The zero
printed for that empty distribution is not a measured latency. The
[November decision](../decisions/2026-11-28-export-e9-typing-owner-acceptance.md)
covered an earlier PDF first-keystroke exception. It does not resolve
this coverage gap.

## Typing in a second document

For a [supplemental control](../evidence/2026-12-19-export-review/README.md#supplemental-cross-document-control)
I exported one copy of the 1 MB fixture and edited another. Only two
test files changed. The same Release binaries handled all 16 HTML rounds
and then all 16 PDF rounds. Admission load was 10.20 with no active
compilers. The range during the rounds was 8.58–14.35 for HTML and
8.34–21.20 for PDF. The entry threshold of 14 does not bound later load.

All 32 exports wrote the expected format with 1,274 omissions each.
The exporting document stayed unchanged and the other received exactly
the scheduled edits. **G0, G1 and G2 passed for both products in this
control** ([receipt](../evidence/2026-12-19-export-review/two-documents.json),
[records](../evidence/2026-12-19-export-review/two-documents.log.gz)).
Xcode reported one passing test and exit 0. The original same-document
test still fails G1 and G2.

Arrows compare typing alone with typing during export in the same build.
Handler time includes the hosted view update. The median difference is
during export minus the control, with a 95% interval from 10,000 resamples
of whole rounds. A sustained sample starts at the eleventh key. The
[original criteria](2026-11-18-export-e9-typing-isolation.md#criteria-version-2-fixed-before-its-first-timed-run)
require at least four contributing rounds per stratum.

| Product | Keys | Contributing rounds | Handler p95 (ms) | Median difference [95% interval] (ms) | Handler ≥16 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| HTML | First ten | 16/16 | 14.506 → 5.867 | −5.314 [−6.547, −4.263] | 3/160 → 0/142 |
| HTML | Sustained | 12/16 | 13.758 → 5.684 | −4.252 [−4.961, −3.621] | 2/320 → 0/129 |
| PDF | First ten | 16/16 | 14.687 → 6.248 | −5.773 [−6.445, −4.614] | 3/160 → 0/160 |
| PDF | Sustained | 16/16 | 14.961 → 5.912 | −6.197 [−6.665, −5.197] | 7/320 → 0/729 |

First-key handler p95 was 7.322 ms for HTML and 7.195 ms for PDF.
Including scheduled start delay, 2/271 active HTML updates and 1/889
active PDF updates took at least 16 ms. The longest were 27.032 and
16.381 ms. Without typing, the longest main run loop slice during a
warm PDF export took 106.1 ms (39.8 ms of main-thread CPU).

These paired bursts have different lengths. Comparing only matching
positions gives a median difference of −5.035 ms over 271 HTML pairs
and −5.845 ms over 422 PDF pairs. Another 467 PDF keys came after the
30-key control burst. The comparison cannot establish that exporting
itself speeds up typing. It measures a different workload from editing
the exported source and leaves physical keystroke-to-screen timing open.

## Local validation

The [test receipt](../evidence/2026-12-19-export-review/tests.json) names
the 21 selected Mac suites. `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1`
exited 0 in one run with six packages (1,992 passed, 11 skipped), both
sandbox probes, 141 hosted tests (three real print cases skipped) and
301 passing preview tests. The hosted Xcode result bundle confirmed the
same counts. An earlier build referenced an expired Sparkle path. Resolving
packages again with unchanged pins and artifact checksum fixed it. With
`TEST_RUNNER_PLAINSONG_PDF_ACCEPTANCE_1MB=1` the acceptance capture returned
51 of 51 planned pages. On December 16 the iPhone 17 Pro simulator on iOS
27 passed all 13 document export and 16 preview cases.

Earlier on December 16 the local Xcode launcher aborted before running
hosted tests. Direct XCTest launches hit the same two save-panel failures
on the reviewed head and candidate. Both passed on December 19 with
Xcode's normal launcher. The EditorKit visible-range fold test exceeded
50 ms twice under load (65.955 and 65.819 ms). It passed alone at 31.059
ms and in the December 19 suites at 29.636 and 26.596 ms. The threshold
is unchanged.

The original long-page timeout also reproduced outside XCTest. See the
[page painting control](../decisions/2026-12-16-export-renderer-boundaries.md#keep-long-offscreen-page-captures-responsive-on-mac).
An early directly launched baseline test passed, but stderr interrupted
a buffered timing record. Its data was rejected. All retained series use Xcode's standard launcher.

## Release renderer checks on December 16

The [release receipts](../evidence/2026-12-16-export-review/release.json)
cover the same embedded helper, SHA-256 `36a671d47ec0b508892c7fd2887b10b682c1a2a1b464dee0c1b8fe6f7ae9fa3b`,
in all four probes. The unsigned disk image checksum matched.

| Executable | arm64 bytes | Universal bytes | Matching archived UUIDs |
| --- | ---: | ---: | ---: |
| Plainsong | 11,062,080 | 22,481,728 | 2/2 |
| PlainsongPDFRenderer | 1,956,448 | 4,020,832 | 2/2 |

The previous arm64 helper was 3,876,864 bytes. The new arm64 slice is 49.5%
smaller. This comparison includes the code changes as well as stripping.

In the December 16 unsigned universal Release build the app and the embedded
renderer are both stripped after dSYM generation. The private archive
contains both dSYMs. The UUID and architecture of each archived
slice matched the shipped executable. The [previous renderer](../evidence/2026-12-15-pdf-export-input/renderer.json)
was unstripped.

```sh
PLAINSONG_UNSIGNED=1 make release
app=build/release/DerivedData/Build/Products/Release/Plainsong.app
folder=docs/evidence/2026-12-15-pdf-export-input
python3 -B "$folder/check-helper.py" "$app"
python3 -B "$folder/check-helper.py" "$app" --parent-exit
python3 -B "$folder/check-helper.py" "$app" --offline
python3 -B "$folder/check-helper.py" "$app" --profile
```

The offline control delays the real preview bootstrap in a disposable
copy until an HTTPS image fails. The recorder closes every loopback TCP
connection immediately. A WebKit view without content rules has to reach
the recorder before and after both file exports. The PDF and HTML must
complete without any connection. The renderer's hash is checked before
launch and the shipped app is never changed. This complements the
Markdown and raw HTML tests. The parser drops raw image tags before they
can exercise WebKit.

The unfiltered controls opened four connections each. The renderer opened
zero in total across PDF and HTML. The unfiltered views logged a sandbox
extension warning, but both loaded the probe, reached the recorder and
reported ready. When the disposable parent was killed with both pipe ends
still held open, EOF and process removal took 1,000.902 ms. The two
temporary-directory-only launches refused export at the network policy
check. Both launches with the container home succeeded.

The short/full/full/short probe returned 847,850 and 6,588,806 bytes per
PDF respectively, with 160 and 1,274 omissions. Peak renderer RSS from
`getrusage(RUSAGE_CHILDREN)` was 78.89 and 85.20 MiB for short PDF, 129.22
and 131.45 MiB for full PDF. These figures exclude independent WebKit
services and the editor. They do not measure the eight-session host budget.

No Developer ID Application identity was available. The release build
settings preserve the renderer identifier when adding the timestamp flag.
Fixture tests reject a missing identifier, runtime, Developer ID authority
or timestamp and any entitlement drift. A real Developer ID build and
notarization remain open. Real Powerbox, printing, accessibility and
physical input also require independent checks.

## How to reproduce the two comparisons

The reviewed base is `0ee9e8bb`. The later main revision
`7746177f6fc6df51b08a5518ccba12cd392adfb6` includes the page planner
from #375 and editor changes from #384. The integration comparison uses
that main revision against its clean merge tree with the same candidate
(`eb9b5622e9538e5d4559cc5a5da37c52cb09dfa5`). The merge tree was built locally without
merging or rebasing the branch.
The test sources are pinned across all four apps. The linked test and
app binaries are distinct. The two document sizes reuse each pair's
signed products after checking their hashes, fixture and package pins.
The supplied replay builds the pair again for each invocation.

```sh
folder=docs/evidence/2026-12-15-pdf-export-input
candidate=ca95c8b4f8eb35a1b951edc8231a1ddff96b4629
main=7746177f6fc6df51b08a5518ccba12cd392adfb6
python3 -B "$folder/selftest.py"
for size in short full
do
    set --
    if [ "$size" = full ]; then set -- --full-pdf; fi
    python3 -B -u "$folder/compare.py" --compare "$candidate" --max-load 14 "$@"
    python3 -B -u "$folder/compare.py" --compare "$candidate" --max-load 14 --integrate-main "$main" "$@"
done
```

A fresh build can leave enough residual CPU load to miss the two-minute
admission window. A series is complete only after all eight launches.
The first attempt on the reviewed base with the full fixture stopped at
five launches when the load stayed above the cap before launch six.
It contributes no samples to the comparison.
