# PDF-first export with a warm-up for each product

On December 16, 2026, I compared main at
`aa36767b97709ab621f7493ec6adec99a87ab284` with the file export changes
from `c3d42bb2777dffc88f08c24504816bf980a6bde6` and the local review fixes
on the same base. This predates the PDF planner in #375 and the editor
changes in #384. The hardware was an eight-core M1 Pro with 16 GB RAM,
macOS 27.0 (26A428) and Xcode 27.0 (27A5194q), arm64 Release with testability.

## What changed

The [December 15 comparison](2026-12-15-export-input.md) covered three
sets of eight launches. The first two ran HTML first and the third ran PDF
first. All 24 warmed only HTML. In that last comparison the PDF maximum
went from 23.140 to 67.526 ms. Two of the three late candidate deadlines
fell before render dispatch. Those measurements still describe the older
builds and their original warm-up policy.

This version starts a user-initiated detached task for encoding and
placeholder counting. The Release test `testPreparationLeavesTheMainThreadForBothProducts`
starts on the main actor and checks the executing thread in both the HTML
and PDF work. It passed along with the three other omission tests. Run
`swift test -c release --package-path Packages/PreviewKit --filter ExportHTMLOmissionCountTests`.
The test checks thread placement and does not measure a displayed frame.

## Procedure

Use [the replay](../evidence/2026-12-15-export-input/replay.sh) with its
base set to `aa36767b97709ab621f7493ec6adec99a87ab284`, the updated
`AppBackedEditorPerformanceTests+ExportInput.swift` in both arms and
`--pdf-first`. The candidate's three production files are the two Mac
export adapters and `PreviewHTMLExportResult+Omissions.swift`. Their
sorted SHA-256 manifest has SHA-256
`019d8e3a6cf11b8c9b5b29053e40826ab3300ca0da558e64280a61f00be33ade`.
Compute it with `shasum -a 256 App/AppState+Export{HTML,PDF}.swift Packages/PreviewKit/Sources/PreviewKit/PreviewHTMLExportResult+Omissions.swift | shasum -a 256`.

Both builds include the same extra preview startup timer in a different
test. `cmp` confirmed byte-identical `PerformanceTests` executables,
SHA-256 `0c36f9e1c22ff2f1cada4b042b6474252f92e9ea8e99b6c244dc4d6c94a66edb`.
The probe uses `Fixtures/large-1mb.md` for HTML and its prefix before
section 161 for PDF. It alternates Return and Backspace in a separate
document starting at 40 ms, every 80 ms. It checks both source texts,
nonempty artifacts and the exact 1,274 HTML and 160 PDF omissions.

Each process runs idle input, `pdf-cold`, `pdf`, `pdf-keys`, `html-cold`,
`html` and `html-keys`. The two cold exports are logged and excluded from
the comparisons. Main-thread CPU covers the operation without scheduled
input. Deadline latency includes the wait until the handler starts and
the time through `displayIfNeeded()` return. The [release typing gate](../release-performance.md)
requires less than 16 ms through the physical display.

## Results

Xcode stopped in `IDELaunchServicesLauncher` before the first hosted
case. I ran the signed Release test host directly with the Xcode platform
XCTest injector after `XCTestIsolationGateTests` passed. The selected case
was `PerformanceTests.AppBackedEditorPerformanceTests/testReturnAndBackspaceDuringExport`,
with `PLAINSONG_EXPORT_INPUT=1` and `PLAINSONG_EXPORT_PDF_FIRST=1`.
Eight fresh processes ran in ABBA BAAB order, A for baseline, B for the
candidate. Each XCTest passed. One-minute load ranged from 136.54 to 219.43
at probe entry. Four processes per build under this load cannot establish
the performance of a release on an idle machine.

XCTest status messages on stderr interrupted some buffered stdout lines.
I separated the complete XCTest messages before parsing the records, checked
the product order, all six exports per launch, every field count and the
96 scheduled keystrokes per launch. The [archive](../evidence/2026-12-16-export-input/pdf-first-samples.txt.gz)
includes every launch and both warm-ups. Its SHA-256 is
`5e98b13f201c9f6b095410c3de566bff6285408807bd392f315a56ad9892c6e1`.
Replaying the following command produced the same summary.

```sh
python3 docs/evidence/2026-12-15-export-input/summarize.py --samples \
  docs/evidence/2026-12-16-export-input/pdf-first-samples.txt.gz
```

Without input, median main-thread CPU time fell 40.7% for HTML and 13.9%
for PDF. Values are medians across four launches in milliseconds. The peak
column summarizes the most expensive measured main-thread interval per launch.

| Product | Build | Whole operation | Main CPU | Peak CPU | Prepared to finish |
| --- | --- | ---: | ---: | ---: | ---: |
| HTML | Main | 2228.420 | 221.184 | 91.081 | 90.742 |
| HTML | Candidate | 2174.981 | 131.102 | 47.641 | 5.257 |
| PDF | Main | 1437.001 | 83.349 | 28.671 | 19.767 |
| PDF | Candidate | 1427.820 | 71.744 | 29.096 | 4.678 |

For input, pool deadlines due before each export completed. The event
counts differ because completion times differ. All times are milliseconds.
The table uses nearest-rank p95. Backspace is a subset of all events.

| Product | Build | Events | p95 | Max | ≥16 ms | Backspace p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Idle | Main | 128 | 14.032 | 93.893 | 4 | 9.286 |
| Idle | Candidate | 128 | 17.127 | 26.825 | 7 | 8.431 |
| HTML | Main | 113 | 41.773 | 96.735 | 12 | 41.773 |
| HTML | Candidate | 111 | 23.160 | 44.453 | 7 | 13.311 |
| PDF | Main | 80 | 32.377 | 169.430 | 13 | 34.193 |
| PDF | Candidate | 69 | 13.240 | 41.839 | 3 | 9.840 |

The three late candidate PDF events were the first Return in launches
2, 3 and 8. Each was due before destination inspection finished and
completed before rendering was dispatched. The longest took 41.839 ms,
including a 16.115 ms wait. All 58 candidate PDF deadlines after dispatch
were below 16 ms. The candidate still missed the diagnostic threshold
seven times during HTML, and idle p95 also increased. A lower p95 here
does not resolve the earlier tail risk. The physical typing gate remains open.
