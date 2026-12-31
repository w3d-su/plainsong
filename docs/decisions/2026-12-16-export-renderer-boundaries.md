# Bound the export renderer and verify both shipped binaries

The app accepts a 1 MiB control frame, a PDF up to 128 MiB and at most
4,096 scaled pages with positive page numbers and finite factors strictly
between zero and one. Verify these before reading the payload. Invalid
metadata or an incomplete transfer fails before the destination write.
The full fixture previously returned about 6.6 MB of PDF and 1,274 omissions.
These ceilings allow larger inputs while bounding the editor's exposure
to an incorrect length or repeated requests.

In the other direction, allow 129 MiB for the source plist (twice the
64 MiB HTML budget for UTF-16 plus metadata), and the existing 10 MiB
raster limit plus 64 KiB for the asset envelope. Limit an operation to
8,192 requests including misses and 256 MiB of image replies. Scheme loads
and discovery can request the same image. PreviewKit still independently
enforces the 32 MiB distinct image and 64 MiB HTML budgets. A single frame
limit would either reject ordinary images or let a control header reserve
space intended for document data.

Both ends use dedicated serial queues. The renderer reserves the original
stdout pipe before AppKit starts. Its export controller loads only the
blocking rule and leaves live rule cleanup to the host. Watch the exporting
session's revision stream only during a transfer. Keep the final revision
and ownership check even when cancellation wins. Quit stops all connected
windows after any termination veto. The renderer also checks for a lost
parent during long captures. Ordinary stops escalate after 500 ms and
cleanup waits are bounded. Waiting for a broken pipe alone leaves an idle
renderer running until its next send.

Keep the strip settings local to the two shipping targets. A global
override would also strip SwiftPM intermediates. Check both dSYMs against
the embedded binaries, keep them private in the same archive and check
the renderer signature on each architecture. Preserve the identifier when
adding the Developer ID timestamp and sign the renderer before the app.
Local XCTest entitlement repair accepts ad hoc or development identities
only, preserves the selected identity and skips hardened or stripped builds.

## Keep PDF followed by HTML off the editor's main thread

[The original paired runs](../perf/2026-12-15-pdf-export-input.md) showed
a regression when HTML followed PDF. Creating a controller after the save
sheet would still start WebKit on the editor's main thread. Prewarming it
would charge unrelated edits for work the user may never request.

Use the same one-use renderer for each file command. The binary retains
its signing identifier and name. HTML returns the standalone UTF-8 bytes
from the existing correlated export barrier and skips PDF capture. The
editor checks the expected format, length, framing and revision. HTML
cannot carry PDF page metadata. Both products go through the same final
ownership and revision checks and one-shot writer. A cancelled save sheet
launches neither renderer. Print keeps the in-process AppKit controller.

This adds a process launch to each HTML export. Compare duration as well
as input latency. The in-process reference remains available to hosted
tests that inspect WebKit, supply a proxy or inject capture errors.

## Keep long offscreen page captures responsive on Mac

The 1,048,962-byte fixture stalled during PDF painting on macOS 27. The
unmodified Release renderer at `e85557de` failed twice at the first full
document in the short/full/full/short probe. Allowing an inactive web view
to keep scheduling work did not fix it. In the same session, queuing a
no-op JavaScript evaluation with a reply immediately after each real
`createPDF` request completed both sequences, including four full documents
with 1,274 omissions each. The host was busy. This is an observed workaround,
not a guarantee about the order or lifetime of WebKit's internal assertions.

Use that extra request only on Mac, for captures on an offscreen controller.
It reads no document data and changes no DOM. Ignore its result. Only the
PDF callback supplies page bytes, and each piece must still parse as one
page. Keep the 60-second deadline, preserve the typed failure if it fires
and release the pending capture on every exit. Increasing the deadline
would delay error recovery without addressing a stalled paint.
