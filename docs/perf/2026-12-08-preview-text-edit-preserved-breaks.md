# Planning a typed character in the preview with preserved line breaks

- Date: 2026-12-08
- Commit: base `49d26a5`, which is the preview text-edit chain with main `e9eb49d` and #347 merged in. Candidate `2389ec3`.
- Environment: Linux cloud container (4 vCPU), Node 22.23.5, Vitest 4.1.12 with JSDOM, load average 0.7–1.2.
- Fixture: `Fixtures/large-1mb.md`, region `## Section 00400` (as in gate PT1). The budget is PT1's: under 2 ms per planned character (`docs/preview-text-editing-design.md` §5).
- Procedure: a temporary Vitest file in each checkout. It plans 60 typed characters (`x` at offsets 20–79) one after another in the section's paragraph, and takes the median and p95 of the last 50. Three workloads:
  - `standard-original`: the paragraph as it is.
  - `standard-wrapped`: the same paragraph with three soft line breaks.
  - `preserve-wrapped`: the wrapped paragraph planned with `lineBreaks: "preserve"`.

  Each process runs all three workloads. The checkouts ran interleaved in the order base, candidate, candidate, base, three times (six processes each).
- Result: pass. Every median is under 1 ms, against the 2 ms budget.

| Workload | Base, median of medians (ms) | Candidate, median of medians (ms) |
|---|---|---|
| standard-original | 0.488 (0.476–0.591) | 0.512 (0.479–0.808) |
| standard-wrapped | 0.496 (0.494–0.601) | 0.540 (0.506–0.874) |
| preserve-wrapped | no model: the block was read-only | 0.442 (0.410–0.768) |

Raw medians in ms, in run order:

- Base standard-original: 0.491, 0.531, 0.486, 0.482, 0.591, 0.476.
- Candidate standard-original: 0.487, 0.604, 0.808, 0.481, 0.537, 0.479.
- Candidate preserve-wrapped: 0.411, 0.474, 0.768, 0.442, 0.410, 0.442.

In `standard` the candidate's only added work per plan is copying each run's offset arrays and comparing an empty break list. Its fastest medians match the base's (0.479 vs 0.476 ms). The higher candidate figures come from one process (the 0.808 run), which was slow in every workload, including preserve. With `preserve`, a paragraph with soft line breaks plans a character in about 0.44 ms; before this change it could not be edited at all.

No keystroke-to-screen measurement is claimed. This change runs only in the page's planner, and only while preview text editing is on: a development switch, off by default. The Swift side and the editor are unchanged.
