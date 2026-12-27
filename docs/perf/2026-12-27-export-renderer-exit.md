# Synthetic verification of coordinated renderer exit

- Date: 2026-12-27
- Commit: local review fix on `phase3-swarm-block-396`
- Environment: macOS host, Swift interpreter, archived December 22 schedules
- Fixture: 16 archived second-document PDF typing schedules, 30 deadlines per round
- Procedure: `bash docs/evidence/2026-12-27-export-renderer-exit/sweep.sh`
- Result: synthetic decision checks only. Release typing acceptance remains open

The implementation coordinates normal child exit only when a repeated edit in
the same text storage predicts a nearby next edit. The schedule replay models
the decision at each whole-millisecond offset. It does not launch the app, issue
real key events, measure child teardown, or measure key-to-screen latency.

The archived model assumes that the character notification follows key arrival
by 0, 5 or 10 ms and that the worker wakes immediately. Under those assumptions,
the predicted wait reduces modeled releases in the 40 ms pre-key collision band,
while adding a bounded wait of at most 100 ms when the prediction arms. The
model has no confidence interval and cannot establish a product improvement.

Focused XCTest coverage in `ExportRendererExitTests` additionally checks that
the response pipe closes before the host releases the request pipe, that a
matching character edit wakes the worker, that cancellation wakes it, and that
an abnormal child exit is still rejected.

The December 22 hosted comparison remains the authoritative residual evidence.
It found the separate 160–600 ms post-export slowdown and did not establish its
cause. The no-regression rule, Release baseline comparison, and physical
keystroke-to-screen measurement are unchanged.
