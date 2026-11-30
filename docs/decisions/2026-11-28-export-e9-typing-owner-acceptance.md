# E9 typing isolation accepted with a PDF first-keystroke exception

Owner decision on 2026-11-28, after a Release re-run of the E9 typing probe on `main` at
`15ec386f` (`docs/perf/2026-11-28-export-e9-typing-rerun.md`). The 2026-11-18 record
(`docs/perf/2026-11-18-export-e9-typing-isolation.md`) left two decisions to the owner.
Both are now taken:

1. The owner accepts PDF's failed G2 first-keystroke clause as an E9 exception. In the
   14 paired rounds with an active PDF export, the first keystroke reached 16 ms in
   10 export bursts and 11 no-export bursts. The slowest export first keystroke took
   30.87 ms, and its same-round control took 13.92 ms. The control shows that a first
   keystroke can exceed the budget after idle even without export. How much export
   contributed to any individual delay remains uncertain.
2. The owner accepts keeping the existing export work on the main thread. In the
   no-typing PDF warm-up, the longest run-loop slice lasted 222.4 ms and used 73.4 ms
   of main-thread CPU. In the typing rounds, the longest wait for a scheduled PDF
   keystroke to start was 182.7 ms. The existing hundreds-of-milliseconds trigger
   covers the separate synchronous 64 MiB artifact-writer measurement.

`docs/export-gates.md` closes the E9 typing item with this exception.
`AppBackedEditorPerformanceTests/testTypingStaysIsolatedFromActiveHTMLAndPDFExport`
passed G0 and G1 for both products and G2 for HTML. PDF's first-keystroke p95 exceeded
the pre-registered 16 ms limit, so the Release test failed.

The first keystroke after idle stays open under §12. In the 1 MiB document, the
no-export first-keystroke medians were 17–28 ms after pauses of about 2–27 s.

The alternatives were to require a passing PDF G2 re-run before closing E9, or to move
or split the export's main-thread work. The owner deferred both in light of the paired
controls and the measured delays during user-initiated exports.
