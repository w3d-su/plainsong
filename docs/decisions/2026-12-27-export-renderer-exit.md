# Coordinate normal renderer exit with recent character edits

December 27, 2026. This changes the end of a successful Mac PDF or HTML transfer
in the one-use renderer described by
[`2026-12-15-pdf-export-input.md`](2026-12-15-pdf-export-input.md).

## Why

The December 22 Release diagnostics found a new wait near process exit. The
pointer call inside `STTextView.keyDown` can wait on the window system before
text storage processes the character change. The longest observed off-CPU
interval was 37.53 ms. The same evidence found a separate 160–600 ms
post-export CPU and scheduling slowdown. This decision addresses the exit
collision only.

## Decision

After the renderer sends a complete artifact, it closes its response pipe and
waits for EOF on its request pipe. The host validates the artifact and response
EOF before closing that request pipe, so only the host releases normal exit.
Both binaries retain the existing successful-exit check, 180-second watchdog,
500 ms stop escalation and revision cancellation behavior.

During capture the host observes character-edit notifications from text storage.
Two edits in the same storage 16–200 ms apart establish an estimated interval.
Notifications less than 16 ms apart update the last timestamp without replacing
the interval, which keeps one editing action from becoming a new cadence. When
the artifact is ready, the worker waits once on its I/O queue when the next edit
is predicted within 50 ms. The wait ends on that storage's next character edit,
a stop, or a 100 ms timeout. A different storage does not release the wait.
Irregular typing, navigation, a first key and edits after the timeout remain
outside the prediction.

The wait is after the complete artifact and before normal child exit. A same-
document edit still cancels through the existing revision watch. A second
document can wake the wait and let the export continue. This adds at most 100 ms
to a successful export in the predicted case. It does not alter the render,
asset, ownership or publication gates.

## Alternatives

Keeping a fixed delay was rejected because it can move the teardown collision to
another key. Bypassing `STTextView` pointer handling was rejected because it
would change native undo and input behavior. Changing process QoS or the app's
scheduling role was rejected because the archived measurements did not isolate
an OS scheduling cause. Returning rendering to the app was rejected because the
December 15 measurements placed WebKit startup inside the first typing deadlines.

## Verification and limits

`ExportRendererExitTests` covers cadence selection, same-storage wakeups,
attribute-edit filtering, cancellation, timeout, response EOF ordering and
abnormal child exit. The synthetic schedule replay is recorded separately in
[`docs/perf/2026-12-27-export-renderer-exit.md`](../perf/2026-12-27-export-renderer-exit.md).
Those checks do not establish a Release latency improvement. The hosted
post-export slowdown and the physical key-to-screen gate remain open.
