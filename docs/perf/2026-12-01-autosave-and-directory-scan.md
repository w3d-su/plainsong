# Large autosaves and directory scans

Measurements used the same M1 Pro Mac, Debug builds, PR #321 at `409d9e3166578cb06d2632124e75bb271ed232c7`, and an updated checkout based on that commit. Each filesystem run used a fresh temporary directory. The runs alternated baseline, updated, updated, baseline. System and filesystem load varied between runs.

| Operation | Baseline median | Updated median | Samples per build |
| --- | ---: | ---: | ---: |
| Durable writer, 1 MiB fixture | 7.39 ms | 3.55 ms | 14 |
| Durable writer, 10 MiB fixture | 81.91 ms | 22.76 ms | 14 |
| Tree scan, default filter, 818 entries | 264.41 ms | 50.53 ms | 10 |
| Tree scan, all 4,836 entries | 1,258.66 ms | 278.34 ms | 10 |

The autosave timer prepares the new UTF-8 bytes and their digest on a utility task for edits of at least 512 KiB. Preparation took another 1.02 ms and 9.23 ms respectively. Once the timer resumes, the app checks its scheduling, document and disk state. The prepared bytes belong to one session revision. If the old text matches the expected disk digest, the writer can compare its exact bytes with the open descriptor at each existing validation point. The final file and directory syncs still occupy the caller.

In the macOS app at `3911597f`, the full synchronous `AppState.save` call on the 10 MiB fixture took **43.44 ms** with ordinary input and **20.39 ms** with the autosave preparation. The four paired rounds alternated arm order after one warm-up per arm. The ordinary samples were 41.58, 46.90, 40.73 and 45.29 ms. The prepared samples were 27.93, 20.62, 19.73 and 20.16 ms. Each round checked the on-disk bytes and the session's clean state. This includes the app's preconditions and post-write state updates. The debounce, background preparation and display refresh fall outside this timer.

The directory scanner inspects up to 64 consecutive entries with the same byte-exact parent spelling through one anchored descriptor chain. It samples each leaf without following links, verifies the parent chain, verifies each leaf again and finally rechecks the chain. The scan time ends when the snapshot is complete. It excludes SwiftUI layout. Both variants returned the same entry counts.

## Reproduction

Run `bash Scripts/daily-latency-probes/run.sh save updated` on the baseline and `bash Scripts/daily-latency-probes/run.sh autosave updated` on the modified checkout. Run `bash Scripts/daily-latency-probes/run.sh scan updated` on both. The save probe checks the digest returned by the writer against the final reread. Preparation and synchronous write times are printed separately. The scanner warms each filter once and alternates filter order.

For the app-level measurement, run the `Plainsong` scheme's `PerformanceTests/AppBackedEditorPerformanceTests/testLargeAutosaveMainActorDuration` on macOS arm64 with `TEST_RUNNER_PLAINSONG_RUN_AUTOSAVE_PROBE=1`, Debug and parallel testing disabled.

The individual samples below are milliseconds. The first half of each row comes from the first invocation for that build.

| Samples | Baseline | Updated |
| --- | --- | --- |
| 10 MiB synchronous writer | 77.99, 87.50, 64.53, 60.63, 68.82, 68.44, 83.05 / 101.75, 183.59, 86.92, 89.06, 163.28, 80.77, 63.48 | 45.12, 19.68, 21.93, 20.33, 19.79, 19.52, 19.09 / 32.08, 22.76, 24.89, 28.07, 22.75, 23.09, 25.90 |
| Default tree | 144.32, 408.16, 395.56, 352.05, 277.97 / 170.61, 284.80, 250.84, 146.74, 141.34 | 35.29, 36.37, 35.43, 35.94, 35.47 / 64.68, 93.50, 68.62, 64.84, 112.55 |
| All entries | 1,083.05, 1,342.89, 1,783.08, 1,564.87, 1,174.43 / 1,432.68, 1,595.66, 1,086.82, 928.25, 1,112.02 | 213.43, 209.22, 223.74, 207.27, 208.65 / 656.99, 674.48, 465.60, 391.55, 332.94 |

An earlier run against `41a470f9`, before the merge from main, gave 43.05 → 21.91 ms for the 10 MiB writer and 894.03 → 219.55 ms for all entries. Both series show a reduction. Their different baseline times limit the precision of any percentage estimate.
