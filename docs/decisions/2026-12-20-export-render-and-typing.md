# Validate export revisions independently of timing and separate the two E9 workloads

## Revision and process lifetime

The 2-second watchdog lets the live preview send its next render when
JavaScript never replies. It clears the dispatch timestamps. A dedicated
export can still receive its exact completion before the 15-second export
deadline. Preserve both deadlines. Store the expected version with the
pending export, ignore unrelated render IDs and fail a matching ID with a
different version. Return the confirmed ID and version from the existing
bridge payload. Keep the HTML barrier for MDX and asset finalization.

Both Mac file formats send the confirmed version as a required field of the
private renderer reply. The parent checks it before reading the body. Drop
a timing sample for another revision. The live session and destination
checks still run immediately before publishing. Extending the dispatch
watchdog would stall live previews. Echoing the request or accepting every
reply with missing timing could authorize the wrong document. The app and
helper ship together. Revision validation alone leaves the JavaScript protocol
unchanged. The [subsequent diagram fix](2026-12-21-export-diagrams-and-input.md)
introduces protocol v10 and the dedicated export flag.

If the stream ends early or a write fails, close the request pipe and
wait up to five seconds on the worker queue for the real termination
status. Preserve the first cancellation or timeout reason. Record only
an abnormal exit code or signal in the system log. Retaining WebKit
stderr could disclose document paths. A successful exit still requires
a complete frame and the expected product.

The worker claims its single exit request under the state lock and makes the
request after releasing it. The request is caller-supplied code, and the main
thread reads the same state. The 500 ms escalation is armed first, so a
request that never returns cannot disarm it.

Keep the transport ceilings of 8,192 requests and 256 MiB of replies,
including repeated reads. Exceeding either stops the transfer with a
limit-specific resource notice. Replying with a placeholder after the
request ceiling would allow unbounded further requests. A missing image
and the 32 MiB distinct-image embedding limit retain their existing
placeholder behavior. Validate UTF-8 directly over the received bytes
with a streaming scalar decoder on older runtimes.

## Offscreen page painting

Limit the extra WebKit reply to windowless captures on macOS 27, where
the [stall was observed](2026-12-16-export-renderer-boundaries.md#keep-long-offscreen-page-captures-responsive-on-mac).
This covers the one-use PDF renderer and the in-process Print controller.
They both paint pages without a window. A window-backed view, iOS and
other Mac versions skip it. Only the PDF callback supplies page data.
The reply runs no document code and cannot extend the 60-second deadline.

The earlier comparison varied both process location and the extra reply.
It cannot attribute the entire 1 MiB PDF duration change to either one.
The [new controlled test](../perf/2026-12-20-export-render-and-typing.md#what-the-extra-webkit-reply-changes)
held process isolation constant. The extra reply shortened long captures
on the test Mac. Both settings produced identical rendered pages. The
version predicate has unit coverage. Actual compatibility on 14, 15
and 26 and printing to a physical device require separate checks.
Recheck a new OS before widening the workaround.

## Proposed E9 acceptance for revision cancellation

The [previous probe](../perf/2026-11-18-export-e9-typing-isolation.md)
typed in the file it exported. The first edit now stops stale renderer
work. In the [December 19 run](../perf/2026-12-19-export-review.md#editing-the-exported-source)
none of 32 rounds could contribute an eleventh active key. Delaying
cancellation or including keys after the export ends would change the
behavior being tested.

Run `Scripts/run-export-html-e9.sh --typing Release`. Each product runs
both scenarios on separate copies of `Fixtures/large-1mb.md`. Each scenario
uses 16 interleaved paired rounds by default, the same warm-duration
offsets, matched idle time, seeded jitter and 30-key control. The actual
export owner is observed in both arms. Keys due before completion count
even when the final write delays their start.

- In the same document, a first key starting while the operation is active
  must yield `.documentChanged` and leave no file. Compare position zero
  against position zero in the control. A completed export before the first
  key must be valid and contributes no cancellation evidence. The
  [follow-up](2026-12-21-export-diagrams-and-input.md#measure-the-end-of-the-operation)
  adds a separate check of the next three scheduled positions.
- In a second document, all exports must commit the requested format with
  1,274 omissions and leave the exporting revision and source unchanged.
  Compare positions 0–9 and 10 onward separately. Each document receiving
  input must contain exactly the scheduled edits in both scenarios.

Each of the four reports must pass independently. G0 requires the operation
and its task to remain untouched during synchronous insertion, the expected
outcome in every round, at least one active first key and keys due during
export in at least 75% of rounds. For each required stratum, at least four
rounds per arm must contribute. Missing coverage fails G1 and G2.

G1 requires the upper end of the 95% interval on the pooled median handler
difference to be at most +1 ms, using 10,000 whole-round bootstrap samples
with seed 20261118. G2 requires first-key p95 strictly below 16 ms and each
stratum's share at or above 16 ms to exceed its control by no more than one
percentage point. Debug timing is informational. Smoke checks correctness
only. The runner rejects missing, duplicate and incomplete reports.

This is a proposed change to the [E9 checklist](../export-gates.md#e9--accessibility-performance-security-and-regression).
It grants no exception for a failed gate. The maintainer decides on this
workload change and the extra startup time and bundle size. The
[release policy](../release-performance.md) still requires a comparable
Release regression check and physical keystroke-to-screen evidence.
