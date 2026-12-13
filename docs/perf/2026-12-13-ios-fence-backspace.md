# Release diagnostics: Backspace before an existing fence

- Date: 2026-12-13 (Mac local time)
- Revisions: original review base `a6702e2e`, pre-Backspace `f7401a65`, candidate `28b2f4f`
- Environment: Apple M4 Pro VM, macOS 26.6.2, Xcode 26.6, iOS 26.5 Simulator
- Result: the candidate closed the new block in every sample. The [16 ms typing
  gate](../release-performance.md) **remains open**: these are synchronous method
  durations, not physical-device key-to-display times.

## iOS input

For each revision, build the EditorKitIOS package with a temporary XCTest using
`xcodebuild -scheme EditorKitIOS -configuration Release ENABLE_TESTABILITY=YES
-destination 'platform=iOS Simulator,name=iPhone 17' build-for-testing` and run
`test-without-building -parallel-testing-enabled NO`. Each sample uses a fresh
`IOSEditorHarness` at offset zero in a document starting with LF, a bare three-backtick
line, `code`, a bare closer, then 1,600 lines of 63 ASCII letters plus LF (100 KiB).
Type three backticks and `swift` one character at a time. Time `insertText("x")`,
`deleteBackward()` and `insertText("\n")` separately using `DispatchTime`. Check
the full session text after timing: the new blank line and closer must precede
the unchanged original document.

On an already booted iPhone 17 simulator, run original, pre-fix, candidate,
candidate, pre-fix, original. Discard ten warmups per run. Each cell shows the
two runs' nearest-rank p95 range in ms (100 samples per run).

| Revision | Insert x | Backspace | Enter | Correct closures |
|---|---:|---:|---:|---:|
| Original | 1.340–1.352 | 1.974–2.046 | 1.894–2.026 | 0/200 |
| Pre-fix | 1.259–1.477 | 2.018–2.282 | 1.905–2.110 | 0/200 |
| Candidate | 1.459–1.662 | 2.265–2.366 | 6.745–6.853 | 200/200 |

The candidate took longer on this workload, especially on Enter. The earlier
builds only inserted a newline, so the Enter timings compare different work.
As an equal-output control, replace both bare marker lines with `abc` and run
pre-fix, candidate, candidate, pre-fix on the same booted simulator:

| Revision | Insert x | Backspace | Enter | Correct closures |
|---|---:|---:|---:|---:|
| Pre-fix | 1.424–1.504 | 2.043–2.061 | 5.859–6.174 | 200/200 |
| Candidate | 1.365–1.478 | 1.920–2.092 | 6.035–6.165 | 200/200 |

These control ranges overlap. They do not rule out a regression. During a separate
run with a freshly booted iPhone 17 Pro simulator per trial and high VM load,
candidate Enter p95 was 13.092–14.507 ms and the maximum was 53.179 ms.
All three builds had individual calls over 16 ms in that run.

## macOS MarkdownCore check

The Release helper probe compared `a6702e2e` with `fd8d221` (MarkdownCore sources
identical to the candidate). Build with `swift build -c release` and link the
temporary caller with `swiftc -O`. Append a three-backtick `swift` opener to 16,384
lines of 63 ASCII letters plus LF. Time `CompletionEngine.complete` after the
second and fifth letters with `tsx` in history, and `MarkdownEditing.apply` for
Enter at the end with `afterTypingFence: true`. Run baseline, candidate, candidate,
baseline, with ten warmups and 150 timed calls per operation per run.

| Helper | Baseline p95 (ms) | Candidate p95 (ms) |
|---|---:|---:|
| Complete sw | 0.242–0.287 | 0.277–0.285 |
| Complete swift | 0.281–0.285 | 0.296–0.306 |
| Enter | 0.310–0.310 | 0.303–0.316 |

Exact completion returned zero rows instead of one; its p95 was slightly higher.
This probe does not include STTextView, completion window rendering or display.
