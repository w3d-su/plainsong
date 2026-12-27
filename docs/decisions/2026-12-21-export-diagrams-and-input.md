# Keep export diagram layout and the first destination check off the typing path

December 21, 2026. This follows the [revision validation change](2026-12-20-export-render-and-typing.md). See the [Release results and counterexamples](../perf/2026-12-21-export-diagrams-and-input.md).

## Finish the page before committing the diagrams

Each Mermaid render measures temporary elements. In a new export page, attaching each SVG right away made every later measurement traverse a growing styled page. The first bounds read per diagram rose eightfold. Keeping the exported SVGs pending until the last measurement made this cost nearly flat. Separately, letting the native asynchronous WebKit call wait for JavaScript to finish substantially reduced the time per diagram in a hidden page.

Bridge v10 identifies the dedicated export request. Its JavaScript receiver returns the render promise. The native call awaits the promise. The page measures in source order, then installs the results through the same generation, wrapper membership, descriptor and sanitization checks. Results belong to this one render. The 64-entry cache and its keys are unchanged. The live preview continues to display diagrams one by one. The export flag also covers Print and the iOS export controller.

The native callback confirms delivery. Only the matching render ID and document version can authorize the subsequent HTML barrier. Keep the two-second preview watchdog and the fifteen-second export timeout. Keep error placeholders, stale-render rejection and image checks. A larger timeout would mask layout growth. Awaiting only the promise still timed out on 320 diagrams. Deferring only the insertions left little time for larger examples.

## Prepare the process once

The first `isUbiquitousItem(at:)` query spends tens of milliseconds initializing Foundation in a new host. After destination inspection, start one utility task on the app's temporary directory while the renderer works. Discard its answer. Count outstanding preparation in the interval from artifact readiness to completion. Check the operation, document revision and authority again after suspension.

The writer still queries the real file and parent at publication and performs the final checks and write in the same synchronous ownership interval. A cached answer for the destination would be stale if its identity or storage changed. Moving just the final write into another task would open a new race with edits and changes of document. The app pays no warm-up during ordinary editing or launch.

Each operation waits independently. If the first query is still running,
cancelling a waiter ends its wait and preserves the destination. Other
windows can continue to use the same preparation. No result is reused as
authority for a write.

## Distinguish renderer deadlines

The initial render still has 15 seconds, independently of the two-second
preview watchdog. Establish one monotonic deadline before dispatch.
Both the timer and the completion handler use it. An expired completion
can reach the main actor before its timeout task gets a turn. Starting a
new relative delay in that task would silently extend the allowed time.
A rejected JavaScript call fails only the matching
pending render. A fulfilled promise alone cannot authorize an export.
Each PDF piece retains its 60-second limit. The worker starts the separate
180-second limit after `Process.run()` returns. It covers the remaining
startup, resource reads, rendering, capture and transfer, including the
child's exit. It does not cover a save panel or the subsequent host write.
Resetting the timer after each asset would permit an unbounded series of
small replies. Keep the existing termination and cancellation checks.
Ordinary stops still allow 500 ms before escalation. Tell the user how to
reduce the document instead of automatically suggesting an identical retry.

The app reads each image for the renderer, and nothing can interrupt an open
or a read inside the kernel, for example on a volume that stopped answering.
Read on a second queue and wait for the bytes, a stop or 15 seconds. An edit,
a cancel, termination or the 180-second limit ends the wait at once. The
renderer starts its own fifteen-second export timer before it requests an
image, so a read that takes this long belongs to an export that has already
failed. The app reports the same time-out. The blocked read keeps one thread
until the kernel returns, then its bytes are dropped. Each worker has its own
read queue, so the next export does not wait behind that read. One queue for
all workers would hold every later export behind a stalled volume. This does
not cover the folder lookup before the process starts.

## Measure the end of the operation

The first edit to the document being exported must still cancel without a
write. For each actual cancellation compare positions 1–3 with exactly the
same positions in the idle arm. Include all three, even if the renderer exits
before the second key. Preserve the original first-key and second-document
tests. The added comparison uses the same whole-round bootstrap, upper
bound of +1 ms and maximum increase of one percentage point in the share
at or above 16 ms. Its handler p95 must also be strictly below 16 ms.
The raw `duringExport` flag still means the deadline precedes completion.
Within the `afterCancellationKey` comparison the historical distribution
field named `duringExport` denotes the export arm, including teardown.

Compare the entire scheduled burst as well as the shared active window
in cold Release measurements. For short PDF the first 32 deadlines are
common to both products. Check all 30 sustained deadlines, each arm's
first 600 ms after completion and the original matched input. The earlier
finish must not remove a slow event from the no-regression assessment.
Neither confidence intervals nor a favorable aggregate exempt a slowdown.

## Keep the renderer in the background

The renderer already has `LSBackgroundOnly` in the executable. Verify the Boolean flag independently on each architecture during packaging. Let WebKit initialize AppKit after receiving a valid request. Keep the parent-death monitor, normal teardown and verified process exit. Each operation still gets a fresh sandboxed renderer. Changing QoS, delaying launch to move a stall past a particular keystroke, or bypassing exit handlers did not consistently improve input. We made no change to cursor handling, undo or text input.

The diagnostics identify time spent waiting on the window system during some Return events. Their polling perturbs the same subsystem. Use the unmodified paired Release products to judge latency. The physical key-to-screen gate and the rule against regressions still apply.
