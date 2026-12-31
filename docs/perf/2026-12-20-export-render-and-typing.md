# Delayed HTML and PDF exports and typing during cancellation

On December 20, 2026 (UTC) I reproduced the #396 regression in a complete Mac
export. Both products reached the renderer's success path. The old parent
refused them after the live preview had released its timing sample. With
the [independent revision check](../decisions/2026-12-20-export-render-and-typing.md)
both exports reached the requested destination. The live watchdog remains
2 seconds and the dedicated render deadline remains 15 seconds.

## Review outcome

**Keep the PR in Draft.** The delayed-completion regression has a
reproduced failure, a positive control and two negative controls. A
160-diagram file succeeded through both File menu commands on the
patched build. Separate attempts still reached the actual initial
render deadline. The [render traces](#where-the-renderer-timed-out)
and [Print traces](#repeated-print-of-the-same-diagrams) distinguish
that failure from losing a diagnostic sample.

The revised [E9 probe](#typing-while-an-export-is-active) passed all
four cases. The [cold comparison](#cold-pdf-and-the-following-html-export-on-main)
shows much shorter first-input delays, some slower matched updates
during short PDFs and a remaining stall at the first file write. This
leaves the typing regression check open. The [painting comparison](#what-the-extra-webkit-reply-changes)
also shows why the entire improvement in PDF duration cannot be
attributed to process isolation.

Actual folder grants and unsigned packaging passed the local checks
[described below](#workspace-access-print-and-packaging). Release signing,
physical input and the remaining device coverage are still outstanding.

## Build and controls

The reviewed head is `489175a492a57ec47fc6bf2f332014f70378c96f`.
I tested a local patch on that head. Its production tree fingerprint is
`fa4dbfb6719366be84d905998569282cddced788d8b7e831d579f5d90781a0e2`.
The [replay instructions](../evidence/2026-12-20-export-render-and-typing/README.md)
give the hash inputs, commands and limitations. The earlier Release build
at `ca95c8b4` and the reviewed head have identical app and package sources.
The separate integration comparison uses `5afbfd3fa1935ebd63a22a617bf5db7a65d969a7`
on `main` and the local patch integrated into a disposable copy of that tree.

The machine was an eight-core Apple M1 Pro with 16 GiB of RAM, macOS
27.0 (26A428) and Xcode 27.0 (27A5194q). Hosted correctness tests use
Debug. Typing probes use arm64 Release with testability. Packaging
and file checks use an ad hoc universal Release build.

## A valid render after the dispatch watchdog

I delayed delivery of the render message by 2.5 seconds in disposable
copies of the built preview page. The real renderer still parsed the
input, posted completion and passed the HTML export barrier. Neither the
renderer binary nor the executable code in the test host changed within
a test arm. The host timings below cover entire tests, including setup.

| Hosted command | Reviewed implementation | Patched implementation |
| --- | --- | --- |
| Standalone HTML to a new destination | Rejected as unreadable, 4.444 s | Wrote HTML, 3.573 s |
| PDF with local and escaping paths | Rejected as unreadable, 3.468 s | Wrote PDF, 3.195 s |

The [release receipt](../evidence/2026-12-20-export-render-and-typing/release.json)
records the separate renderer probes. The older helper produced 381,239
HTML bytes and 10,556 PDF bytes without a timing sample or a separate
revision. Its parent had no way to distinguish this success from a
reply for the wrong source. The patched helper returned the same sizes
and the same HTML digest, with confirmed version 11 and no timing.
HTML finished in 3.683 s and PDF in 3.121 s, including process launch.
The parent now validates that version before reading the body.

A matching ID carrying the wrong version failed after 3.104 s. A
16-second delay triggered the 15-second render deadline after 16.086 s
including launch. Both replies contained zero artifact bytes. The
renderer transport rejects replies without a version, foreign revisions,
excess bytes and an abnormal exit after a complete reply. An unrelated
timing record is discarded.

### Real diagrams without an injected delay

I ran both original preview bundles unchanged. The older and patched
renderer binaries used the same sandboxed test parent, which inspected
the response before the app's acceptance check. The parent recorded
the body even for an old reply that the reviewed app would reject.
The initial 40 diagrams were a size check. The 80-diagram document is
only 5,830 bytes. In the 160-diagram follow-up I reversed which build
went first for each product. I then repeated that sequence with a
one-minute entry load at or below 6. Time covers the full helper invocation.
A missing sample does not establish the exact render duration.

| Source and product | Build | Time (s) | Render (ms) | Version | Body check |
| --- | ---: | ---: | ---: | ---: | ---: |
| [40 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid.json) | Fix | 1.881 | 855.914 | 11 | 40 SVGs |
| [80 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid.json) | Fix | 6.341 | absent | 11 | 80 SVGs |
| [80 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid.json) | Reviewed | 6.856 | absent | absent | 80 SVGs |
| [80 PDF](../evidence/2026-12-20-export-render-and-typing/mermaid.json) | Reviewed | 2.668 | 1933.931 | absent | 80 PDF labels |
| [80 PDF](../evidence/2026-12-20-export-render-and-typing/mermaid.json) | Fix | 7.040 | absent | 11 | 80 PDF labels |
| [160 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid-160.json) | Reviewed | 7.219 | absent | absent | 160 SVGs |
| [160 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid-160.json) | Fix | 16.492 | absent | absent | timeout, no bytes |
| [160 PDF](../evidence/2026-12-20-export-render-and-typing/mermaid-160.json) | Fix | 6.594 | absent | 11 | 160 PDF labels |
| [160 PDF](../evidence/2026-12-20-export-render-and-typing/mermaid-160.json) | Reviewed | 6.639 | absent | absent | 160 PDF labels |
| [160 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid-160-repeat.json) | Reviewed (repeat) | 16.490 | absent | absent | timeout, no bytes |
| [160 HTML](../evidence/2026-12-20-export-render-and-typing/mermaid-160-repeat.json) | Fix (repeat) | 16.369 | absent | absent | timeout, no bytes |
| [160 PDF](../evidence/2026-12-20-export-render-and-typing/mermaid-160-repeat.json) | Fix (repeat) | 15.946 | absent | absent | timeout, no bytes |
| [160 PDF](../evidence/2026-12-20-export-render-and-typing/mermaid-160-repeat.json) | Reviewed (repeat) | 16.161 | absent | absent | timeout, no bytes |

The 80-diagram responses on the fixed build include both complete
artifacts with no timing record. The reviewed HTML response had the
same missing sample. Its PDF finished the render in 1.934 s and still
had timing. Even one input at one size can take either route.

The 160-diagram test also found a separate problem. On the first run,
the candidate HTML request hit a real timeout at an entry load of 26.50
and returned no data. It was the only timeout out of those four requests.
On repetition, the four individual loads ranged from 5.32 to 6.08.
**Both formats timed out on both builds.** All five failed requests
remain in the table. Lower machine load did not guarantee completion.
The original renderer sends the same timeout reason for two different
waits. Those unmodified replies do not locate the failing stage.

### Where the renderer timed out

I added monotonic timestamps around the existing waits in a separate
[arm64 Release build](../evidence/2026-12-20-export-render-and-typing/renderer-phases.json).
The renderer code changes consist of these timestamps. The page and
both deadlines were unchanged. Every invocation started a fresh parent
and child. The first and last calls were controls with 80 diagrams.
The middle eight used 160 diagrams in two opposite orders.

| Input and product | Render wait (s) | HTML barrier (s) | PDF capture (s) | Result |
| --- | ---: | ---: | ---: | --- |
| 80 light HTML | 8.334 | 0.187 | — | 80 SVGs |
| 160 light HTML | 15.841 | — | — | Render timeout |
| 160 dark HTML | 15.838 | — | — | Render timeout |
| 160 dark PDF | 5.975 | 0.377 | 0.250 | 160 labels on 2 pages |
| 160 light PDF | 15.689 | — | — | Render timeout |
| 160 light PDF | 15.389 | — | — | Render timeout |
| 160 dark PDF | 15.675 | — | — | Render timeout |
| 160 dark HTML | 15.843 | — | — | Render timeout |
| 160 light HTML | 15.832 | — | — | Render timeout |
| 80 light PDF | 6.751 | 0.197 | 0.127 | 80 labels |

All seven timeouts in this trace occurred during `renderForExport`,
before the HTML barrier, page capture or the additional paint reply.
The elapsed wait includes setup inside the call and resumption of
the task. It does not isolate JavaScript CPU time. Every refusal had a
zero-byte body. All three successes carried the expected revision and
no timing record. The late-render fix preserves these results. It cannot
make a document finish before the 15-second deadline. The cause of
the longer waits remains open. This small diagnostic series cannot
estimate a timeout rate or establish a theme effect.

### Whole application, unchanged 160-diagram file

The [File menu run](../evidence/2026-12-20-export-render-and-typing/desktop.json)
used a fresh home-directory workspace for each ad hoc Release copy. I
checked the native host code section, entitlements, preview bundle and
nested renderer against the corresponding build before and after the
run. Both builds used the same 11,850 source bytes. I selected HTML
first and PDF second, with no edits or injected delay.

| Build | HTML | PDF |
| --- | --- | --- |
| Reviewed | Render failure notice, no file | Render failure notice, no file |
| Patched | Success, 3,438,531 bytes and 160 SVGs | Success, 48,473 bytes and two pages |

The [content check](../evidence/2026-12-20-export-render-and-typing/diagrams.py)
found all 160 ordered Input, Render and Result triples in both formats.
The two PDF pages are 800 × 14,386 pt and 800 × 5,508 pt. They contain
114 and 46 rows. All label rows were disjoint and the smallest distance
from the text to a page edge was 41.527 pt. The original app's generic
failure notice does not identify the failing step. The controlled delayed
tests and the separate renderer replies above establish the timing bug.

I also inspected the [rendered pages](../evidence/2026-12-20-export-render-and-typing/desktop-paint.json)
with Poppler 26.11.0 at 72 dpi. They contain 480 outlined nodes and
320 connectors. The final diagram on page 1 ends 30 pixels above
the bottom. The next diagram starts 12 pixels below the top of page 2.
The minimum gap between diagram rows is 42 pixels on both pages. I
visually checked the start, the break between diagrams 113 and 114
and the end of the document.

### Repeated Print of the same diagrams

With this source the patched app timed out twice on Print after the two
file exports. I relaunched each build separately. On both builds the
first Print reached the native panel, which showed page 1 of 19. I
cancelled. On both builds the second Print reported that the export
took too long. Print uses the imageable paper aspect ratio, unlike the
long pages of the screen PDF. No job was sent.

The [separate Debug probe](../evidence/2026-12-20-export-render-and-typing/print-trace.json)
recorded timestamps immediately before and after each awaited stage in a
disposable copy. It called Print three times in the same session with
three seconds between requests. The injected runner returned false
instead of starting a panel. The production source snapshots exclude diagnostic
statements. The table gives the initial render time for each request.

| Build | Request 1 (s) | Request 2 (s) | Request 3 (s) |
| --- | --- | --- | --- |
| Main at `5afbfd3f` | 15.059 timeout | 15.017 timeout | 15.009 timeout |
| Reviewed | 6.000 completed | 15.013 timeout | 15.012 timeout |
| Patched | 6.019 completed | 15.018 timeout | 15.014 timeout |

In the two completed requests the HTML barrier took 0.335 and 0.322 s.
Capture took 0.279 and 0.289 s and delivered 19 pages to the test runner.
All seven timeouts preceded the HTML barrier and `createPDF`. This path
also failed on main, where the extra paint reply is absent. The traces
locate the failing stage but do not identify the cause of the initial
render stall. These were sequential diagnostics under varying load.
They cannot compare failure rates. Large repeated Print remains open.

## Renderer failures and HTML memory

An early EOF can race the process termination callback. The worker now closes
the request stream and waits at most five seconds on its I/O queue for the
exit status. A nonzero status or signal identifies the renderer failure in
the log, while the notice offers a retry. Stderr stays private. The exit
code alone cannot distinguish an out-of-memory kill from every other cause.
Cancellation and the outer timeout retain priority.

The parent still enforces 8,192 image requests and 256 MiB of transferred
data across all reads. Each refusal now gives the user the specific limit
and a way to reduce the document. Missing and disallowed images and the
32 MiB distinct-image embedding limit still use placeholders. Tests cover
request 8,193 and repeated transfers against a test byte allowance. Empty
HTML and empty PDF follow their own failure paths.

In [isolated validation](../evidence/2026-12-20-export-render-and-typing/validation.json)
the input was an already allocated 64 MiB HTML document. Four-byte
characters spanned 64 KiB boundaries. Two fresh processes per method
each validated it five times, then rejected an invalid last byte.
Every two-byte sequence also agreed with the previous UTF-8 decoder.

| Validator | Median of ten calls (ms) | Increase in peak RSS in each process (bytes) |
| --- | ---: | ---: |
| Prior String conversion | 22.807 | 67,190,784 |
| UTF8Span on macOS 27 | 21.560 | 32,768 |
| Scalar fallback forced on macOS 27 | 42.761 | 32,768 |

These values isolate the validation step. They exclude the cost of acquiring
the data, WebKit and the document writer. The fallback trades additional
worker CPU time for a smaller memory peak. Its timing on older systems
remains unmeasured.

## Translated renderer

The [Rosetta probe](../evidence/2026-12-20-export-render-and-typing/translated.json)
used the x86_64 slice of the universal renderer, verified byte for byte,
with an arm64 sandboxed parent. The delayed HTML and PDF cases returned
version 11 with no timing. The wrong-version and timeout controls returned
the intended reasons and zero bytes. Both short and both full PDF runs
completed with the expected omission counts. The translated process still
uses this Mac's hardware and WebKit. A native Intel machine and macOS 14,
15 and 26 remain untested.

## Workspace access, Print and packaging

I built `PLAINSONG_UNSIGNED=1 make release` and used a fresh outer bundle
identifier, `app.plainsong.editor.review396`, to isolate the test from the
owner's stored grants and recovery state. The sandbox entitlements, arm64
host code section and complete nested renderer matched the Release app.
The system Open panel granted a home-folder workspace. Save panels selected
new destinations both inside the workspace and one level outside it.
The parent directory was never opened as a workspace.

| Check | Observed result |
| --- | --- |
| Direct PNG and legal in-workspace symlink | Both HTML files contained the two original PNGs byte for byte. Both PDFs painted the red and green images. |
| Symlink escaping the workspace | All four exports reported one omission. Both HTML files had an accessible placeholder. Each PDF retained the alt text and rendered zero blocked blue pixels. |
| Separate Save grants | Both formats wrote at both locations. Granting a destination outside the opened folder did not expand image access. |
| Print | The one-page system Print panel opened and was cancelled. No job was sent. |

I rendered both Powerbox PDFs a second way at 108 dpi with Poppler.
All pixels matched between destinations. The dashed outline around the
last placeholder reached the page edge. Its complete text was visible.

A separate control opened a folder under `/private/tmp`. Both builds
refused the default HTML and PDF destinations before publication with
`linkOrNonRegularDestination`. No output appeared. This notice covers
several preflight checks, so the exact path component remains unknown.

The unsigned disk image passed checksum and filesystem image verification.
I mounted it read-only and checked all 106 files and symbolic links against
the built application. The host and renderer passed strict nested signature
verification. Their stripped arm64 and x86_64 UUIDs matched the packaged
symbols. Both declare macOS 14 as the minimum. The host imports the newer
UTF-8 validation symbol weakly on both architectures. The renderer executable
is 4,037,216 bytes, 16,384 bytes larger than the reviewed helper.

Two separate, unmodified full-fixture PDF probes each returned 6,588,806
bytes with the expected 1,274 omissions. Peak renderer RSS was 166,723,584
to 167,624,704 bytes. This excludes the parent and WebKit processes.

The control page made four loopback connections before and four after
the isolated HTML and PDF requests. The renderer made zero. Both runs
without the required container environment refused the render. After
termination of the test parent the renderer was reaped in 17.393 ms.

The Developer ID verifier rejected the ad hoc build as expected. No
Developer ID Application identity was available. Trusted timestamps,
a real Developer ID signature on both architectures, notarization,
stapling and Gatekeeper acceptance of that signed product remain open.

## What the extra WebKit reply changes

I kept the isolated renderer in both arms and changed only the predicate
that queues a reply after each windowless page capture. A enables the reply
on macOS 27. B disables it. Both arm64 Release executables used the same
preview bundle in both orders. Each invocation ran in a fresh sandboxed
parent and child. The elapsed seconds cover launch through the complete
transfer. The app's Save panel and file publication are outside this test.
The load column gives the one-minute values at the start of the four
individual runs in that row.

| Order and input | Pages each | Reply on (s) | Reply off (s) | Load range |
| --- | ---: | ---: | ---: | ---: |
| [ABBA](../evidence/2026-12-20-export-render-and-typing/paint.json) · short | 7 | 2.241, 1.546 | 1.984, 1.485 | 7.71 – 11.61 |
| [ABBA](../evidence/2026-12-20-export-render-and-typing/paint.json) · full | 51 | 7.444, 7.244 | 22.253, 22.775 | 7.71 – 11.61 |
| [BAAB](../evidence/2026-12-20-export-render-and-typing/paint-repeat.json) · short | 7 | 1.939, 1.569 | 1.989, 1.682 | 4.13 – 5.20 |
| [BAAB](../evidence/2026-12-20-export-render-and-typing/paint-repeat.json) · full | 51 | 7.609, 7.571 | 18.464, 18.343 | 4.13 – 5.20 |

For the full fixture, all four runs with the reply finished between
7.244 and 7.609 seconds. All four without it finished between 18.343 and
22.775 seconds. The medians were **7.508 and 20.359 seconds**. For the
short fixture the corresponding medians were 1.754 and 1.833 seconds
and the ranges overlapped.

Across both orders, every 7-page file contained all 160 headings and
every 51-page file contained all 1,274. I compared the extracted text,
dimensions and rasterized output at 72 dpi for all **464 pages**. The
text and pixel digests agreed for every document of the same size across
both orders and settings.

The extra reply explains a large change in long-document duration even
with process isolation held constant. This experiment does not estimate
an independent effect of moving to another process. The first-input
comparison below measures the whole change. The test also cannot
establish how WebKit schedules work internally. I restricted this
workaround to macOS 27 with no attached window, including offscreen
Print. A visible window and other OS versions skip the reply.

## Typing while an export is active

A same-document edit stops stale work. Waiting for ten more edits before
counting a sustained sample made the [original check](2026-12-19-export-review.md#editing-the-exported-source)
unsatisfiable. The [proposed E9 change](../decisions/2026-12-20-export-render-and-typing.md)
keeps the cancellation check and measures sustained input in another
document while the first one finishes exporting.

I ran the same revised test sources and runner against the reviewed
implementation and the local fix. This is a comparison within #396.
The separate cold-start comparison below uses main. The Release command
was `Scripts/run-export-html-e9.sh --typing Release` under the shared Xcode
lock. Each of four cases uses 16 paired rounds with an idle-matched
30-key control, matched jitter, four warm-duration offsets, alternating
order and three post-completion keys. Tail keys do not enter the active
sample. Each round checks the edited text. In the second-document case it
also checks the exporting revision, source, product and omission count.

Here the historic E9 term **handler** starts immediately before
insertion and includes the awaited SwiftUI editor update. The test checks
that the update generation advanced. **Due** adds the measured start delay.
The separate cold comparison uses different time boundaries.

G0 checks coverage and behavior. G1 caps the upper 95% confidence bound
of the median handler difference at +1 ms within each stratum. G2 requires
first-key handler p95 below 16 ms and a change in the share at or above
16 ms of at most +1 percentage point in each stratum. Coverage requires
a first key starting during export, inputs due in at least 12 rounds and
at least four contributing rounds in each required stratum. The
[recalculation](../evidence/2026-12-20-export-render-and-typing/audit-typing.py)
checks 10,000 whole-round draws per stratum against the raw reports.

In the table, active means the export was still active when the first
key started. Covered means at least one scheduled key was due before
completion. First p95 measures the first handler. Due p95 includes queue
delay for all eligible keys. P indicates pass and F indicates failure.
Times are in milliseconds.

| Build and scenario | Active / covered rounds | Due keys | First p95 | Due p95 | G0 / G1 / G2 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Reviewed](../evidence/2026-12-20-export-render-and-typing/e9-baseline.json) · Same HTML | 16 / 16 | 16 | 6.559 | 8.620 | P / P / P |
| [Reviewed](../evidence/2026-12-20-export-render-and-typing/e9-baseline.json) · Same PDF | 16 / 16 | 16 | 6.500 | 8.594 | P / P / P |
| [Reviewed](../evidence/2026-12-20-export-render-and-typing/e9-baseline.json) · Second HTML | 16 / 16 | 274 | 6.194 | 7.517 | P / P / P |
| [Reviewed](../evidence/2026-12-20-export-render-and-typing/e9-baseline.json) · Second PDF | 16 / 16 | 890 | 9.450 | 6.980 | P / P / P |
| [Fix](../evidence/2026-12-20-export-render-and-typing/e9-candidate.json) · Same HTML | 16 / 16 | 16 | 6.536 | 7.336 | P / P / P |
| [Fix](../evidence/2026-12-20-export-render-and-typing/e9-candidate.json) · Same PDF | 16 / 16 | 16 | 6.553 | 6.976 | P / P / P |
| [Fix](../evidence/2026-12-20-export-render-and-typing/e9-candidate.json) · Second HTML | 16 / 16 | 286 | 6.381 | 7.436 | P / P / P |
| [Fix](../evidence/2026-12-20-export-render-and-typing/e9-candidate.json) · Second PDF | 16 / 16 | 916 | 6.008 | 6.661 | P / P / P |

For each position range, counts and handler p95 are control / export. The median
difference subtracts the control median from the active median. Late
share is the corresponding difference in percentage points (pp).

| Build and scenario | Positions | Control / export | Handler p95 | Median Δ | Upper 95% | Late Δ (pp) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Reviewed · Same HTML | 0 | 16 / 16 | 22.810 / 6.559 | -10.804 | -8.495 | -50.000 |
| Reviewed · Same PDF | 0 | 16 / 16 | 25.650 / 6.500 | -10.792 | -8.114 | -56.250 |
| Reviewed · Second HTML | 0–9 | 160 / 144 | 20.210 / 5.686 | -6.261 | -5.256 | -18.750 |
| Reviewed · Second HTML | 10+ | 320 / 130 | 17.990 / 5.636 | -5.104 | -4.452 | -10.312 |
| Reviewed · Second PDF | 0–9 | 160 / 160 | 20.352 / 6.242 | -6.208 | -5.398 | -24.375 |
| Reviewed · Second PDF | 10+ | 320 / 730 | 19.753 / 5.744 | -6.358 | -5.751 | -19.062 |
| Fix · Same HTML | 0 | 16 / 16 | 22.427 / 6.536 | -9.967 | -6.281 | -43.750 |
| Fix · Same PDF | 0 | 16 / 16 | 24.700 / 6.553 | -10.051 | -7.640 | -50.000 |
| Fix · Second HTML | 0–9 | 160 / 149 | 17.913 / 5.758 | -5.755 | -5.003 | -17.500 |
| Fix · Second HTML | 10+ | 320 / 137 | 18.911 / 5.746 | -4.888 | -4.379 | -13.750 |
| Fix · Second PDF | 0–9 | 160 / 160 | 19.782 / 5.774 | -6.248 | -5.477 | -24.375 |
| Fix · Second PDF | 10+ | 320 / 756 | 19.418 / 5.824 | -5.712 | -5.318 | -16.562 |

### What the revised check does and does not show

Both Release commands exited 0. On each implementation the 32 active
same-document edits all cancelled without producing a file. The other
32 exports committed while the second session changed. The fixed build
provided 137 sustained HTML inputs from 12 rounds and 756 sustained PDF
inputs from 16 rounds. An independent replay of the bootstrap and
correctness checks agreed with all eight reports.

The first key measurements use just 16 values per case. The p95 is
therefore the largest observation. The candidate first p95 was higher
than the reviewed build for same-document PDF (6.500 to 6.553 ms) and
second-document HTML (6.194 to 6.381 ms). I ran the two builds
separately. The rounds alternate the control and active arms within
each build.

The negative within-build differences need care. In all four fixed
workloads the **idle first key** p95 was 22.427–25.049 ms. Its median
main-thread CPU time was 13.236–15.024 ms. With export active the median
first-key CPU time was 4.396–4.655 ms. Both implementations show this
asymmetry. The gates test interference against that control. They do
not demonstrate that exporting makes typing faster.

Two of the 916 second-document PDF inputs reached 16 ms when queueing
was included. At zero-based round 2, position 17, the wait was 17.700 ms
and the hosted update took 3.667 ms. At round 12, position 49, the values
were 3.930 and 12.464 ms. Both started while the export was active.
There were no other due-to-update overruns on this build in the revised
workload and none in the reviewed run. G2 covers the handler measurement
and a relative share threshold. The broader release rule remains open.

The [admission history](../evidence/2026-12-20-export-render-and-typing/admissions.json)
includes all invocations of the formal test. Four attempts on the fixed
build deferred before collecting any samples. The reviewed measurement
started at load 5.71 and ended at 4.09. The fixed run started at 5.24
and ended at 3.97. Boundary observations within rounds reached 13.12
and 13.10 respectively. Each host logged the same eight connection messages at
startup, including seven code 4097 errors. No test was skipped and every
report was complete. Neither the two-round smoke run nor any deferred
attempt contributes to these measurements.

## Cold PDF and the following HTML export on main

Each [pinned replay](../evidence/2026-12-15-pdf-export-input/README.md)
compares main (A) with the local integration (B) in eight new app
processes ordered ABBA BAAB. All 38 test files have identical hashes
in both arms and in the [previous review](2026-12-19-export-review.md).
This keeps the revised E9 test out of the cold-start comparison. A host
performs paced and idle edits, a PDF with edits and a PDF without, then
the same two HTML runs. HTML always exports all 1,048,962 bytes. Short PDF
uses the first 132,076 bytes and full PDF uses the entire file. Each launch
requires a one-minute load of at most 14. Short 3 and Full 2 also
required load at or below 6 at series entry.
This additional check followed mixed sustained results on short PDF and
a long main completion in Full 1. Each of these two repeats reused the
preceding signed products for that size. Launches within each series
kept the same ceiling of 14.

The editing document receives Return at 40 ms and Backspace at 120 ms.
This pair repeats every 160 ms. **Due** includes waiting for the main
thread, handling the edit and updating the hosted view. **Start** begins
when the handler starts. Both end before physical presentation. All
latencies are in milliseconds unless marked otherwise. Percentiles use
nearest rank. The arrows run from main to the integrated candidate.

### All active deadlines

These rows include both keys in the first pair and every input due before
completion. A slower export can include many more inputs. Idle rows give
the per-series reference without export.

| Series and active task | Inputs | Start p95 | Due p95 | Due ≥16 | Due max |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Short 1 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-short/summary.tsv) | 78 → 84 | 46.354 → 7.330 | 109.894 → 9.981 | 10 → 0 | 149.174 → 15.185 |
| [Short 1 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-short/summary.tsv) | 97 → 118 | 8.361 → 6.914 | 36.032 → 7.804 | 9 → 1 | 92.827 → 17.686 |
| [Short 1 idle](../evidence/2026-12-20-export-render-and-typing/integrated-short/summary.tsv) | 128 → 128 | 17.368 → 16.724 | 19.217 → 18.427 | 33 → 19 | 20.950 → 22.337 |
| [Short 2 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-short-2/summary.tsv) | 78 → 82 | 47.531 → 6.324 | 110.124 → 8.101 | 11 → 1 | 187.664 → 22.720 |
| [Short 2 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-short-2/summary.tsv) | 94 → 119 | 9.196 → 5.320 | 30.204 → 6.853 | 7 → 1 | 48.027 → 17.997 |
| [Short 2 idle](../evidence/2026-12-20-export-render-and-typing/integrated-short-2/summary.tsv) | 128 → 128 | 14.046 → 15.574 | 15.987 → 18.134 | 6 → 11 | 21.308 → 28.217 |
| [Short 3 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-short-3/summary.tsv) | 75 → 83 | 39.214 → 8.018 | 91.935 → 9.769 | 10 → 2 | 118.255 → 26.239 |
| [Short 3 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-short-3/summary.tsv) | 95 → 121 | 6.688 → 6.506 | 42.786 → 7.822 | 8 → 1 | 75.400 → 18.307 |
| [Short 3 idle](../evidence/2026-12-20-export-render-and-typing/integrated-short-3/summary.tsv) | 128 → 128 | 18.719 → 18.709 | 21.122 → 20.733 | 49 → 49 | 23.328 → 21.979 |
| [Full 1 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-full/summary.tsv) | 1738 → 386 | 14.208 → 5.351 | 16.344 → 7.035 | 104 → 1 | 191.274 → 23.229 |
| [Full 1 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-full/summary.tsv) | 98 → 118 | 7.486 → 6.588 | 33.425 → 8.433 | 9 → 0 | 62.404 → 14.052 |
| [Full 1 idle](../evidence/2026-12-20-export-render-and-typing/integrated-full/summary.tsv) | 128 → 128 | 14.526 → 16.230 | 16.812 → 18.278 | 8 → 13 | 19.814 → 21.547 |
| [Full 2 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-full-2/summary.tsv) | 897 → 395 | 18.480 → 5.645 | 20.611 → 7.614 | 188 → 1 | 119.347 → 31.894 |
| [Full 2 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-full-2/summary.tsv) | 95 → 120 | 7.554 → 5.505 | 43.961 → 7.315 | 8 → 1 | 88.964 → 16.438 |
| [Full 2 idle](../evidence/2026-12-20-export-render-and-typing/integrated-full-2/summary.tsv) | 128 → 128 | 18.563 → 19.478 | 19.920 → 20.726 | 32 → 42 | 27.749 → 23.069 |

### First pair and time to finish

The eight first inputs are two per process across four processes per arm.
Finish is the median duration of the four exports with concurrent edits.

| Series and active task | First pair due p50 | First pair due ≥16 of 8 | Finish p50 (s) | Change (s) |
| --- | ---: | ---: | ---: | ---: |
| Short 1 PDF | 91.688 → 6.995 | 8 → 0 | 1.546 → 1.670 | +0.124 |
| Short 1 HTML | 5.658 → 6.404 | 1 → 1 | 1.960 → 2.330 | +0.370 |
| Short 2 PDF | 107.207 → 5.942 | 8 → 0 | 1.535 → 1.641 | +0.106 |
| Short 2 HTML | 5.667 → 5.29 | 0 → 1 | 1.883 → 2.371 | +0.487 |
| Short 3 PDF | 67.572 → 5.72 | 8 → 1 | 1.543 → 1.655 | +0.112 |
| Short 3 HTML | 4.956 → 6.23 | 0 → 1 | 1.944 → 2.474 | +0.530 |
| Full 1 PDF | 108.111 → 5.541 | 8 → 0 | 31.214 → 7.762 | -23.453 |
| Full 1 HTML | 6.451 → 4.318 | 1 → 0 | 1.963 → 2.362 | +0.399 |
| Full 2 PDF | 77.5 → 6.072 | 8 → 0 | 17.848 → 7.994 | -9.853 |
| Full 2 HTML | 5.351 → 5.085 | 1 → 1 | 1.902 → 2.437 | +0.534 |

### Sustained input at identical deadlines

For each adjacent pair of launches, remove the initial Return and
Backspace. Keep the same deadlines before the earlier finish in that
pair. This controls for export duration and retains the original order.
Counts in the late columns are the number of updates at or above 16 ms.

| Series and active task | Inputs per arm | Start p95 | Start ≥16 | Due p95 | Due ≥16 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Short 1 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-short/matched.tsv) | 70 | 5.775 → 6.327 | 0 → 0 | 8.687 → 8.137 | 2 → 0 |
| [Short 1 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-short/matched.tsv) | 89 | 8.361 → 6.228 | 3 → 0 | 36.032 → 7.349 | 8 → 0 |
| [Short 2 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-short-2/matched.tsv) | 69 | 7.517 → 6.324 | 0 → 0 | 12.891 → 7.973 | 2 → 1 |
| [Short 2 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-short-2/matched.tsv) | 86 | 6.693 → 5.163 | 2 → 0 | 30.204 → 6.833 | 7 → 0 |
| [Short 3 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-short-3/matched.tsv) | 67 | 5.789 → 8.018 | 0 → 0 | 8.397 → 9.048 | 2 → 0 |
| [Short 3 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-short-3/matched.tsv) | 87 | 6.688 → 5.981 | 2 → 0 | 42.786 → 7.484 | 8 → 0 |
| [Full 1 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-full/matched.tsv) | 378 | 13.666 → 5.294 | 4 → 0 | 15.862 → 7.027 | 18 → 1 |
| [Full 1 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-full/matched.tsv) | 90 | 7.486 → 6.561 | 2 → 0 | 33.425 → 7.357 | 8 → 0 |
| [Full 2 PDF](../evidence/2026-12-20-export-render-and-typing/integrated-full-2/matched.tsv) | 387 | 17.579 → 5.611 | 34 → 0 | 19.528 → 7.026 | 57 → 1 |
| [Full 2 HTML](../evidence/2026-12-20-export-render-and-typing/integrated-full-2/matched.tsv) | 87 | 7.554 → 5.427 | 3 → 0 | 34.034 → 7.045 | 7 → 0 |

### Improvements and regression signals

All five series show substantially shorter waits during the first PDF.
On main all 40 first-pair keys reached 16 ms. The integration had one.
For the following HTML the corresponding counts were three and four.
The first-pair HTML median was higher in Short 1 and Short 3 even
though the overall HTML due p95 fell in every series.

Short PDF cost an extra 0.106–0.124 s over the three short series.
The following 1 MiB HTML cost an extra 0.370–0.534 s across all five
series. Durations and changes are rounded independently.
The full PDF completed sooner in both series. One main run in Full 1
took 57.923 s. I kept that sample. Full 2 reused the same signed
products and its eight launch loads ranged from 3.13 to 5.52. Its
median full PDF time on main was lower than in Full 1 but still more
than twice the integrated result.

The [pooled analysis](../evidence/2026-12-20-export-render-and-typing/paired-input.tsv)
keeps the short and full PDF series separate. The median paired change
is the median of differences at identical deadlines. The last column
counts launch pairs whose median due time increased. These observations
share the same host. They do not supply independent hardware replications.

| Matched input after the first pair | Keys per arm | Start p95 | Due p50 | Due p95 | Due ≥16 | Median paired due change | Pairs with higher median |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Short PDF | 206 | 5.939 → 6.784 | 5.559 → 5.833 | 9.379 → 8.323 | 6 → 1 | +0.321 | 9 / 12 |
| HTML after short PDF | 262 | 7.625 → 5.413 | 5.927 → 5.650 | 37.172 → 7.294 | 23 → 0 | −0.399 | 5 / 12 |
| Full PDF | 765 | 15.698 → 5.491 | 7.136 → 5.496 | 18.167 → 7.026 | 75 → 2 | −1.802 | 0 / 8 |
| HTML after full PDF | 177 | 7.554 → 5.810 | 5.544 → 5.470 | 34.034 → 7.224 | 15 → 0 | −0.266 | 3 / 8 |

**The short PDF evidence is mixed.** Matched start p95 was worse in
two series. In Short 3 both start and due p95 rose. Across all three
series, the 108 matched Return keys had a worse due p95 (8.687 to
9.318 ms). The 98 Backspaces improved (11.112 to 7.067 ms). This split
was exploratory. Across the combined short PDF inputs, handler wall
p95 went from 1.531 to 3.395 ms while handler CPU p95 went from
0.947 to 0.923 ms. Wall time alone cannot distinguish scheduling from
other waits.

The matched start medians for the following HTML rose slightly as well,
from 4.547 to 4.600 ms after short PDF and 4.473 to 4.579 ms after full
PDF. Idle due p95 worsened in Short 2 and both full series. Idle inputs
also exceeded the budget on both builds. The remaining variance makes
it difficult to assign the small increases to a particular change.
These are reasons to withhold a no-regression verdict under the
[release policy](../release-performance.md).

### Which inputs were late on the integration

Nine inputs across all active exports took at least 16 ms from deadline
to hosted update. Five were the first Return, one on PDF and four on
HTML. Their handler wall times were 10.231–12.633 ms, with less than
0.9 ms of handler CPU time on each. The other four were due after
the PDF artifact was prepared and before the operation ended. Handling
started after completion. The longest took 31.894 ms, including 27.468 ms
in the queue. Its handler used 0.625 ms of CPU time.

The [finish intervals](../evidence/2026-12-20-export-render-and-typing/finish.tsv)
span `didPrepareArtifact` through `didFinishOperation`. They include
the last revision check, write, cleanup and result feedback. Main also
encodes HTML inside this interval. This is an outer bound on writer
time. The first PDF has concurrent edits and the next PDF does not.

| PDF input | Launches per arm | First PDF median | Second PDF median | Following HTML with edits, median |
| --- | ---: | ---: | ---: | ---: |
| Short | 12 | 41.580 → 25.422 | 17.625 → 1.909 | 82.479 → 3.435 |
| Full | 8 | 97.213 → 28.987 | 72.840 → 4.623 | 81.110 → 3.185 |

Every first PDF on the integration spent more than 20 ms in this
interval. Nine deadlines fell inside it and four missed the budget.
The second PDF and both HTML runs stayed below 6 ms in all 20 processes.
The fixed order cannot distinguish first use from format or concurrent
typing. I investigated those effects separately.

### First file written in a new process

To investigate queued inputs near the end of some PDF runs, I measured
the synchronous writer separately. This code already runs on main.
I used a disposable copy of the patched #396 Release build with timestamps
around the writer's stages. Each launch made four exports to separate
new local files from the same 132,076 bytes. Half the launches started
with HTML. Half started with PDF. The editor received no keystrokes.

In the [first four processes](../evidence/2026-12-20-export-render-and-typing/publication.json)
the median writer time was 30.609 ms for the first file and 2.135 ms
for the next 12. The slow interval followed the first write in both
product orders. The publication step alone took 25.757–33.037 ms on the
first file. Neither the initial ownership check nor the staging write
accounted for most of the delay.

I then measured the actual calls to `FileManager.isUbiquitousItem(at:)`
within that step in [eight more processes](../evidence/2026-12-20-export-render-and-typing/ubiquity.json).
Both arms awaited a detached task before exporting. Only one arm queried
the app's temporary directory in that task. Both arms still checked
the destination and its parent synchronously on every write. All 64
destination and parent checks returned false.

| First file in each process | Processes | First destination query, median (ms) | Writer, median (ms) | Writer range (ms) |
| --- | ---: | ---: | ---: | ---: |
| No prior query | 4 | 24.225 | 27.588 | 21.397–32.474 |
| Earlier query on a background thread | 4 | 0.253 | 2.722 | 2.339–3.746 |

The background call itself took 25.803–29.302 ms. This identifies a
first-use cost on this machine. The answer to that query cannot authorize
a different path. The shipping patch adds no preliminary query, cache or
asynchronous write. These observations explain a plausible source of
queueing without proving what happened during any particular keystroke.
Cloud files, a real Save grant, different storage and other OS versions
may behave differently. The first synchronous write remains a risk
to the physical latency target.

## Regression coverage

The [test receipt](../evidence/2026-12-20-export-render-and-typing/tests.json)
summarizes the run. With `TEST_RUNNER_PLAINSONG_PDF_ACCEPTANCE_1MB=1`
I ran `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1` with a
shared Xcode lock. The full run exited 0 with 3,662 passes, 32 skips and
zero failures.

| Scope | Passed | Skipped |
| --- | ---: | ---: |
| Six Swift packages | 1,995 | 11 |
| Mac app | 1,292 | 13 |
| Mac UI | 31 | 0 |
| Performance tests, Debug | 43 | 8 |
| Preview JavaScript | 301 | 0 |

Among the Mac app cases, 158 export and Print tests passed across 23
suites. Three real Print cases were opt-in. The remaining skips include
native input and diagnostic workloads. The host recorded 419 runtime
warnings about SwiftUI test environments, scene storage and thread
priority. The two warnings pointing to the export isolation fixture
matched the earlier run at that fixture. The focused worker and feedback
run recorded none.

The 1 MB PDF acceptance case planned and produced 51 pages at scale 1
with its sentinels intact. In-process capture took 5.33 seconds. This
Debug result includes the injected sentinels and excludes rendering
before capture. The generated list, code and table cases also preserved
all 700, 800 and 2,000 markers respectively. A transport test observed
status 23 and signal 9 after early exits. A complete HTML reply followed
by exit 17 was also refused. A clean exit with a truncated reply still
failed validation.

The independent iPhone 17 Pro simulator run on iOS 27 passed 13
document export tests and 38 preview tests, with no skips. Both the
late render and wrong-version controls ran on iOS. This simulator
result leaves actual device input and provider behavior open.

The Mac export and Print counts above come from the result bundles.
One WebKit diagnostic was interleaved with the successful test for
releasing the controller and its web view. Counting lines that start
with `Test Case` would omit that case. I compared all 161 case names
and results with the separate integration run. The two result sets
agree exactly.

For the main integration, the production fingerprint was
`dfe9421582f98c817aa5ced4b56cf455319470aaf25e49d011bd8f0d18cdfd48`.
It matches the paired Release measurements. The integrated PreviewKit
suite passed 279 tests with three optional probes skipped. The 23 Mac
export and Print suites passed 158 tests with three skips. The 1 MB
acceptance case again produced all 51 planned pages at scale 1 in
5.31 seconds of Debug capture. I did not run the entire repository test
matrix a second time on this integration.

The [integrated renderer](../evidence/2026-12-20-export-render-and-typing/integration-slow.json)
also passed the four delayed-reply checks. I staged the exact signed
arm64 binary from Short 2 with the same preview resources. HTML and PDF
returned version 11 without timing in 3.859 and 3.199 s. The HTML digest
matched the packaged universal build. The wrong revision and the timeout
returned no bytes in 3.285 and 16.089 s respectively. I verified the
original renderer and preview digests again after staging.

A separate APFS disk image test confirmed that the writer refused the
volume root and committed inside a subfolder. All three real print-sheet
tests still skipped when explicitly enabled. The host had no configured
CUPS destination. Opening the one-page and 19-page Print panels leaves
printing, cancellation of a running job and supersession in the sheet
unverified.

The three Release statistics tests, six pinned comparison self-tests and
three signature verifier mock tests passed. The CI tooling suite passed
80 tests, including all five checks of the E9 log verifier. An unrelated
agent-context replay skipped for missing archives. All 64 iOS tooling
tests passed without skips when the lock was free. Three earlier attempts
reported five skips apiece while another job held the shared lock. The
separate counts in this section do not add to the full run above.

## Decision still required

Keep #396 in Draft for this review. The maintainer must decide whether
to adopt the two E9 workloads and accept the measured startup and bundle
costs. The earlier same-document sustained gate has no qualifying sample
after cancellation. Its historical exception does not carry forward.

The [release rule](../release-performance.md) blocks a typing regression
even below 16 ms. Hosted handler, layout and display updates cannot
establish the required physical key-to-screen interval. None of these
tests supplies that physical measurement.

The remaining checks include Developer ID signing with trusted timestamps,
notarization, stapling and Gatekeeper on the signed product. Actual
macOS 14, 15 and 26, native Intel hardware and printing to a device were
unavailable here. The sandbox run used an isolated identity and local
files. It does not cover a distribution identity or cloud provider.
