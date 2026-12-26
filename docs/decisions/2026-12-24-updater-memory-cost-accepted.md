# The updater's memory cost is accepted, and U-G8's memory half is a budget gate

Owner decision on 2026-12-24. U-G8 (`docs/auto-update-plan.md` §5) asked for typing latency
and app host RSS to be unchanged with the updater running. Host RSS is not unchanged, so the
gate could not close without a decision. The owner accepts the measured cost:

| Paired run | Host RSS with the updater (median) | Paired median change |
| --- | ---: | ---: |
| 2026-12-02, Debug (`docs/perf/2026-12-02-updater-typing-memory-ab.md`) | 156.05 MB | +2.6 MB, higher in 19 of 20 pairs |
| 2026-12-15, Release (`docs/perf/2026-12-15-updater-validation.md`) | 135.422 MiB | +1.531 MiB, higher in 13 of 20 pairs |

The evidence for the 400 MB release budget is the Release run, where the highest host RSS with
the updater was 142.031 MiB. The first run used Debug products, so its 156.05 MB does not count
toward that budget. In-app updates are Must for 1.0 (V5). Both builds in each run link Sparkle,
so the change comes from running the updater. The second run varied too much between pairs to
pin down its size.

Only the memory half of U-G8 changes. It now asks for host RSS within the release performance
memory budget, with the updater's cost recorded. Typing latency must still be unchanged with
the updater running. That half closes on the app-backed Release run of 2026-12-15, which found
no consistent slowdown: the paired median differences for ordinary input, pair insertion and
marked text went both ways (+0.033, −0.099 and +0.172 ms), and all 240 hosted edits stayed
below 16 ms. The run cannot prove the two are equal.

The acceptance covers the measured cost. It does not cover a clearly larger one in a later
run, and it does not close physical key-to-screen latency, which stays open under
`project-reference.md` §12.

Alternatives: keep "unchanged" for host RSS too, which neither run met; or
ship 1.0 with updates off, which contradicts V5.
