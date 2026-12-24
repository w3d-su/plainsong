# Completion and fence state after binding revocation

- Date: 2026-12-23 UTC
- Commit: review follow-up on `353cf1e3`. The [production input digest](2026-12-20-completion-colons.md#reproduction)
  is `f31a3eb57dae2ffd72b98157614be2d23f8922700268ae9512963f54c25c0456`.
- Environment: M1 Pro, macOS 27.0 (26A428), Swift 6.4, arm64 SwiftPM Debug,
  pinned STTextView 2.4.1. Build and tests used the shared native test lock.
- Fixtures: an opener typed above a balanced block, a language prefix, an
  unordered list and a two-column Markdown table.
- Procedure: build the EditorKit package tests with two jobs and run
  `swift test --skip-build --filter 'Completion|EditorDocumentBindingLifecycleTests|EditorLineBreakConversionTests'`.
- Result: 104 passed, one opt-in live Zhuyin test skipped, zero failures.
  The [typing gate](../release-performance.md) remains open. This run collected
  zero Release or physical key-to-screen samples.

The application already passed the editor when dismantling its view. A direct
call without the editor left the freshly typed opener active after completion
cancellation and binding revocation. The failing assertion checked the same
caret with the binding gone. Requiring the editor at every call closes this
gap without adding a lookup to ordinary typing.

The tests exercised a real MarkdownSTTextView with AppKit key events. In all
six comparisons, Option-Return and Option-Tab with suggestions visible produced
the same source and selection as with the list closed. The path tests also
covered stale rows. These checks supplement the [earlier isolated probe and
historical timings](2026-12-23-completion-review.md).

Repeat the hosted Release comparison against the final baseline, including
immediate YAML colon dismissal. Measure physical key-to-screen latency below
16 ms with no regression and complete the [desktop checks](../m4-checklist.md#completion-engine).
