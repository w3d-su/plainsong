# Typing in a second editor while exporting a PDF

On December 15, 2026 I compared `0ee9e8bb` on `main` with `c07be773` on an
eight-core M1 Pro with 16 GiB RAM, macOS 27.0 and Xcode 27A5194q. Both
products use the arm64 Release configuration. The new executable moves
WebKit initialization, rendering and capture to a separate process. The
editor still owns the revision check and final write. The [decision](../decisions/2026-12-15-pdf-export-input.md)
describes the boundaries.

## Where the first two deadlines went

Two instrumented launches of `c8eda469`, the baseline used in
[G](https://github.com/w3d-su/plainsong/pull/394), located the initial stall.
The [startup samples](../evidence/2026-12-15-pdf-export-input/startup.json)
are separate from the performance comparison. Times are milliseconds.

| Diagnostic launch | 1 | 2 |
| --- | ---: | ---: |
| One-minute load at entry | 12.05 | 18.58 |
| `WKWebView` initialization interval from invocation | 24.394–124.216 | 9.724–52.297 |
| Controller factory returned at | 207.080 | 94.805 |
| Return delay before handler | 171.448 | 60.798 |
| Return start to display | 103.406 | 70.529 |
| Return due to display | 274.854 | 131.327 |
| Backspace delay before handler | 196.901 | 52.621 |
| Backspace start to display | 3.607 | 4.137 |
| Backspace due to display | 200.508 | 56.758 |
| Duration of destination inspection | 0.310 | 0.234 |

Both 40 ms Return deadlines fell inside WebKit construction. Both 120 ms
Backspaces waited behind the previous input. Destination inspection started
at 310.188 and 165.232 ms. Pagination had yet to start. This motivated
isolating the controller and keeping destination approval in the app.

## Procedure

The [replay](../evidence/2026-12-15-pdf-export-input/README.md) uses G's
`AppBackedEditorPerformanceTests/testReturnAndBackspaceDuringExport`. Each
fresh launch creates a separate 1,048,600-byte editing session. It invokes
the app command with a deterministic destination choice, then sends Return
and Backspace at fixed 80 ms intervals while exporting `Fixtures/large-1mb.md`.
The short PDF is G's 132,076-byte prefix. Full PDF and HTML use all 1,048,962
bytes. Each eight-launch series uses ABBA BAAB order, with A for `main`
and B for the candidate.
There is no pre-warmed PDF controller. The observer records the renderer's
own dispatch and completion times using system uptime.

Each launch includes paced and idle input controls, PDF with typing, PDF
alone, HTML with typing and HTML alone, in that order. The driver checks
source, selection and revision, the committed file and the expected 160 or
1,274 omitted images. It keeps sending pairs until the export finishes and
at least 32 keys have run. The active set includes each deadline before the
completion time. The first pair has the same two deadlines in every launch.
A slower export can dilute an active-window percentile by admitting more
ordinary keys. Compare first-pair counts, absolute slow counts, maxima and
export times alongside pooled p95.

Times from deadline to `displayIfNeeded` include main-actor queueing. The
start-to-display interval excludes that wait. A sample at or above 16 ms
misses the frame budget. Host main-thread CPU excludes the renderer and
WebKit. It cannot establish total CPU or energy savings. The app still pays
its own cold WebKit cost when the subsequent HTML export starts.

## Short PDF results

The [short series](../evidence/2026-12-15-pdf-export-input/short/summary.tsv)
contains 960 inputs, 32 successful exports and 758 main-loop intervals of
at least 2 ms. Launch entry loads ranged from 8.6 to 21.6 on `main` and
10.0 to 17.4 on the candidate. All 38 test source hashes matched. The
linked test executables differed, as recorded in the
[build manifest](../evidence/2026-12-15-pdf-export-input/short/manifest.json).
The tests link against different host modules. This is a loaded-machine
comparison with four fresh processes per arm.

| Milliseconds unless indicated | `main` | Renderer |
| --- | ---: | ---: |
| PDF first Return and Backspace, median | 122.135 | 6.956 |
| PDF first pair, maximum | 263.448 | 13.863 |
| PDF first pair, ≥16 ms | 8/8 | 0/8 |
| PDF active, ≥16 ms | 14/80 | 1/87 |
| PDF active, due to display p95 | 119.754 | 9.256 |
| PDF active, maximum | 263.448 | 27.994 |
| PDF active, wait p95 | 73.164 | 2.114 |
| PDF active, start to display p95 | 15.749 | 7.769 |
| PDF active, Return p95 | 124.516 | 9.256 |
| PDF active, Backspace p95 | 73.144 | 9.151 |
| Idle control, due to display p95 | 19.134 | 19.297 |
| PDF with typing, median completion | 1,509.127 | 1,751.792 |
| PDF alone, median completion | 1,190.385 | 1,572.174 |
| PDF alone, median host main-thread CPU | 93.101 | 22.731 |
| Following HTML, due to display p95 | 27.755 | 61.419 |
| Following HTML, first pair ≥16 ms | 3/8 | 8/8 |
| Following HTML, maximum | 80.745 | 135.025 |
| HTML with typing, median completion | 1,980.697 | 2,288.816 |

The first pair met the 16 ms budget in all four candidate launches. The
whole active window still had one miss. In launch 5 the artifact was ready
at 1,707.397 ms. Backspace was due at 1,720 ms. The command completed at
1,743.863 ms and the key started at 1,743.958 ms. The 23.958 ms wait and
4.036 ms update total 27.994 ms. The deadline overlapped final publication.
The samples cannot attribute that entire wait to a particular system call.
The app preserves the synchronous ownership check and one-shot write.

The first PDF invocation took longer. The following HTML export now starts
WebKit cold in the app. Its first pair regressed in this fixed order. This
series does not measure HTML launched first. The app still creates no
renderer for HTML, Print or a cancelled PDF panel.

## Full PDF results

The [full series](../evidence/2026-12-15-pdf-export-input/full/summary.tsv)
contains 3,786 inputs, 32 successful exports and 6,050 intervals of at least
2 ms. The full run used a separate build. The [manifest](../evidence/2026-12-15-pdf-export-input/full/manifest.json)
matches the short series on the source revisions, fixture, 38 test source
hashes and renderer text-section hash. The two linked test executables
again differ. Entry loads ranged from 19.8 to 30.4 on `main` and 16.7 to
27.9 on the candidate. Compare each arm with its own idle controls.

| Milliseconds unless indicated | `main` | Renderer |
| --- | ---: | ---: |
| PDF first Return and Backspace, median | 142.726 | 5.788 |
| PDF first pair, maximum | 201.024 | 15.935 |
| PDF first pair, ≥16 ms | 8/8 | 0/8 |
| PDF active, ≥16 ms | 347/1,518 | 328/1,560 |
| PDF active, due to display p95 | 20.175 | 19.035 |
| PDF active, maximum | 201.024 | 34.660 |
| PDF active, wait p95 | 6.947 | 4.634 |
| PDF active, start to display p95 | 17.086 | 17.416 |
| PDF active, Return p95 | 20.840 | 19.958 |
| PDF active, Backspace p95 | 19.075 | 18.128 |
| Idle control, due to display p95 | 20.315 | 19.863 |
| PDF with typing, median completion | 28,251.267 | 30,732.577 |
| PDF alone, median completion | 21,810.997 | 24,460.133 |
| PDF alone, median host main-thread CPU | 787.869 | 56.953 |
| Following HTML, due to display p95 | 39.877 | 92.375 |
| Following HTML, first pair ≥16 ms | 2/8 | 8/8 |
| Following HTML, maximum | 90.601 | 156.857 |
| HTML with typing, median completion | 2,074.345 | 2,322.304 |

The initial PDF stall decreased in all four launches. Sustained input still
exceeded 16 ms. Even after excluding the wait, 156 of 1,560 candidate
inputs reached 16 ms compared with 128 of 1,518 on `main`. Of the 328
late candidate inputs, 327 finished after dispatch and before the artifact
was ready. One Backspace overlapped publication in launch 8. The editor
started handling it 18.704 ms late. The idle p95 also missed 16 ms, so
these measurements do not isolate the cause of the remaining delays.
The PDF startup improvement passes the first-pair check. The sustained
typing budget remains open.

## Renderer cost

The [standalone measurements](../evidence/2026-12-15-pdf-export-input/resources.json)
used the Release helper in a fresh sandboxed parent for each render. At this
revision the strip switch applied only to the host app. The measured helper
was unstripped. The parent ran the short, full, full and short fixtures in order
with no workspace grant. Each PDF had the expected image omission count.
The ranges cover two observations per size.

| Source bytes | Renderer user and system CPU (ms) | Renderer peak resident memory (MiB) |
| ---: | ---: | ---: |
| 132,076 | 411.261–468.665 | 87.016–88.109 |
| 1,048,962 | 2,517.077–2,539.594 | 130.781–132.109 |

These measurements exclude the editor and independent WebKit services.
The probe had no typing or file destination. The numbers describe the
short-lived process alone. Measuring the change in whole-app memory or
total CPU would require simultaneous measurements of the parent and all
services in both builds.

## Correctness controls

The first two hosted attempts failed before the helper entered Swift.
Xcode had included extra test entitlements in the sandbox-inheriting tool.
After restoring the local test helper's declared entitlements, the next
attempt reached WebKit but failed to open the content rule store with only
`TMPDIR`. A separate four-launch control with the same executable failed
twice without the sandbox home and succeeded twice with it. The initial
Release series at `9a0f821f` stopped during the second launch with a
`CancellationError`. None of those partial runs enter the tables.

The [non-test Release check](../evidence/2026-12-15-pdf-export-input/renderer.json)
verified the unstripped embedded executable in a locally signed arm64 app
with its main executable stripped and updates disabled. The renderer was 3,876,864 bytes and had
only the app-sandbox and inheritance entitlements. An older queued host sent
the pre-asset-context request and the renderer refused it. With the current
request, two launches with the sandbox home returned 10,556-byte PDFs for
revision 11. Both temporary-directory-only controls reported a content rule
error. The renderer's SHA-256 stayed identical across these checks.

The local app-hosted checks cover the actual PDF command, nested images,
symlink refusal, remote-image blocking with a positive loopback control,
invalid MDX, interrupted streams, timeout, supersession, edits before
publication and preserving existing destinations. The in-process reference
is used for DOM inspection and injected faults. Separate comparisons
exercise the renderer and check PDF text, page counts, highlighted code
and raster pixels under the invocation theme.

`make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1` used the 20
export suites listed in the [test receipt](../evidence/2026-12-15-pdf-export-input/tests.json)
as `XCODE_TEST_TARGETS`. The first aggregate ran the previous dependency
inventory and failed its target and dependency assertions. Retrying that
binary gave the same result. The updated inventory also asserts that only
the Mac app embeds the helper and the helper uses only MarkdownCore and
PreviewKit. The final aggregate recompiled the test and passed.

| Run | Passed | Skipped | Failed |
| --- | ---: | ---: | ---: |
| Six Swift packages | 1,991 | 11 | 0 |
| Mac export tests | 127 | 4 | 0 |
| Preview frontend | 301 | 0 | 0 |
| iOS 27 simulator app export | 13 | 0 | 0 |
| iOS 27 simulator preview export | 15 | 0 | 0 |
| CI tooling | 72 | 1 | 0 |

The opt-in `ExportPDFAcceptanceAppTests/testLarge1MBAcceptanceOptIn`
subsequently passed with `TEST_RUNNER_PLAINSONG_PDF_ACCEPTANCE_1MB=1`.
The in-process pagination reference planned 51 pages and captured 51,
at 800 pt maximum width with no shrinking. The three other Mac skips
require a real print sheet. The iOS tests use an iPhone 17 Pro simulator
and cover directory grants, single-file access, revoked access and the
shared export lifecycle.

Physical keyboard-to-display time, a real save sheet with Powerbox grants,
iCloud, accessibility, physical printing and distribution signing remain
separate from these automated checks. The [E9 acceptance item](../export-gates.md)
stays open.
