# Release editor input and host RSS during a Sparkle request

- Date: 2026-12-15
- Commit: `c8eda469a28c9f457c3e6eb58aaa18e139c6b727` plus the update
  validation probes on `phase3-update-validation`. The five Swift files changed for
  these probes matched the isolated source snapshot byte for byte.
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro, arm64,
  16 GiB RAM. Both hosts used Release, `ENABLE_TESTABILITY=YES`, version 99999,
  `PLAINSONG_UPDATE_VALIDATION`, no `DEBUG`, two Xcode jobs and one test at a time.
- Fixture: `Fixtures/large-1mb.md` in the public editor, eight warm sessions from
  `Fixtures/perf-500kb.md` and two settled Markdown and MDX previews based on
  `Fixtures/perf-100kb.md`. The [release gates](../release-performance.md) require
  typing below 16 ms and host RSS below 400 MiB. The hosted test measures through
  the SwiftUI layout turn. Physical keystroke-to-screen latency remains open.
- Procedure: build both arms once using `Scripts/update-validation/run.py` and run
  `test-without-building` against the isolated products. The smoke and paired
  measurement commands are described in [the update plan](../auto-update-plan.md#51-local-update-validation).
- Result: 20/20 measured pairs completed. All 240 hosted edit timings fell below
  16 ms. All 40 host RSS samples fell below 400 MiB. The paired median host RSS
  change was +1.531 MiB with the updater. U-G8 still needs an owner decision on
  the observed difference. These measurements cannot establish equivalence.

## Product comparison

The standalone recovery build ran first with `DEBUG` enabled for its fixture stores.
Both performance hosts were then built from the same snapshot with that condition
removed. A is a copy of the Release products before rebuilding B. The two host
property lists differ only at `PLAINSONG_UPDATES_ENABLED`. The 23,028,128 bytes
preceding `LC_CODE_SIGNATURE`'s data offset in both executables have SHA-256
`8d206a2a0f3fb1d3780eb631a0d30e3c5bdee64b4e3db9b41a0099023d03210f`.
The entire `PerformanceTests` executable matches across arms with SHA-256
`6f3945f3b44479bc8366da55ab859a36214916e42b78c5337910cd51e209c16e`.
Both test bundles contained all required preview resources. Their three fixture
files matched the worktree bytes at 1,048,962, 501,935 and 91,486 bytes respectively.

## Request evidence

Arm A has `PLAINSONG_UPDATES_ENABLED=NO`. Arm B has it set to `YES`. Both link
Sparkle 2.10.0. Only B constructs the updater after workspace attachment. The
validation build calls `checkForUpdatesInBackground()` and adds the host PID to
the request. The server keeps the socket open without returning an appcast.
No update was offered, downloaded or installed. This exercises an outstanding
request. It does not measure feed parsing, signature verification or installation.

The first smoke ran during other builds and provides functional evidence only.
The server observed no request from A (PID 83209) and one GET from B (PID 83391),
with `User-Agent` `Plainsong/0.1.0 Sparkle/2.10.0` and `X-Plainsong-Host` `83391`.
The path was `/996bfcb3-7391-4591-a639-356831a216ed/appcast.xml` on localhost
port 56154. Both XCTest cases passed. Times below are `CLOCK_UPTIME_RAW` nanoseconds.

| Arm | GET received | Host start | Host end | Socket closed |
| --- | ---: | ---: | ---: | ---: |
| A | — | 963770975263083 | 963771076844750 | — |
| B | 963781048290625 | 963781408556333 | 963781514838291 | 963781597755583 |

The [December 2 run](2026-12-02-updater-typing-memory-ab.md) used a windowless
EditorKit handler. These measurements invoke real input methods on an app-backed
editor, require a new representable update generation, and check both the native
and session text. Each timing covers one edit. The four marked-text samples cover
three composition updates and the final commit. Host RSS comes from
`MACH_TASK_BASIC_INFO.resident_size` after both preview markers settle. WebKit
helper numbers describe processes appearing since the pre-preview snapshot.
They can include unrelated helpers and are diagnostic only.

## Paired Release run

The isolated run used the same products between 10:24:20 and 10:30:08 Taipei
time. A wrapper waited for other builds and tests to stop, held the shared lock,
and sampled process names and load during the run. No compiler or other Xcode
test driver was observed in 422 snapshots (median interval 813 ms). Polling can
miss shorter activity. The one-minute load average ranged from 16.0 to 97.7
after earlier builds, so this was a shared machine. Free disk stayed above
4.39 GiB. The equivalent command with the built products is

```sh
DIR=build/update-validation-mw79j8oe
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock \
  /usr/bin/python3 Scripts/update-validation/run.py performance --pairs 20 --reuse-products "$DIR"
```

The runner repeated smoke, warmed both workloads in BA order, then alternated
AB on odd pairs and BA on even pairs. Each arm used a fresh host per workload.
All 86 XCTest processes succeeded. All 43 A processes made zero requests. All
43 B processes made one Sparkle GET each with the matching path, PID and user
agent. Each request started at least 132.855 ms before the host interval and
stayed open at least 11.409 ms beyond it. The intervals include fixture setup,
so they enclose the individual edits and settled RSS reads. No measured
samples were dropped or repeated. The first pair served as the pilot.

| Example | PID | GET received | Host start | Host end | Socket closed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Repeat smoke B | 6461 | 964411930993666 | 964412063848958 | 964412163979791 | 964412175389166 |
| Pair 1 typing B | 6674 | 964436948690750 | 964437090425041 | 964437504411708 | 964437684745958 |
| Pair 1 memory B | 6713 | 964444863055875 | 964445035189708 | 964446162779625 | 964446183159041 |

| Measure | A median (max) | B median (max) | Median of paired B−A | B higher |
| --- | ---: | ---: | ---: | ---: |
| Ordinary input, ms | 5.006 (6.956) | 4.905 (5.547) | +0.033 | 11/20 |
| Pair insertion, ms | 3.564 (6.556) | 3.489 (5.268) | −0.099 | 8/20 |
| Maximum of three marked updates and commit, ms | 5.290 (10.077) | 5.031 (9.195) | +0.172 | 10/20 |
| Host RSS, MiB | 134.320 (141.969) | 135.422 (142.031) | +1.531 | 13/20 |
| WebKit helpers, MiB | 307.023 (311.875) | 306.961 (310.547) | +0.375 | 11/20 |

The slowest input in each arm was a marked-text commit (A pair 2, B pair 17).
The paired median host RSS difference was +1.930 MiB on AB rounds and −0.695 MiB
on BA rounds. Individual differences ranged from −5.594 to +7.078 MiB. This
variation limits attribution of the whole difference to Sparkle. Each memory
sample saw four new WebKit helpers. The budget applies to host RSS alone.

### Individual samples

Row 0 is warm-up, excluded from the statistics. Times are ordinary input, pair
insertion, three marked updates and commit in order. Memory is host / helpers.
The [compressed measurements](../evidence/2026-12-15-updater-validation/summary.json.gz)
include all 80 measured processes, the request intervals, load and budget checks.
The uncompressed `summary.json` has SHA-256
`2013a798f7748513c3292eddb75d3c4e0c53461d53365814efe4758af339b43f`.

| Pair | A edits (ms) | A RSS (MiB) | B edits (ms) | B RSS (MiB) | B PIDs (typing / memory) |
| ---: | --- | --- | --- | --- | --- |
| 0 | 4.737 / 3.428 / 3.148 / 2.017 / 2.141 / 5.431 | 134.19 / 297.31 | 5.473 / 3.020 / 4.937 / 2.323 / 4.348 / 4.281 | 136.02 / 298.47 | 6523 / 6565 |
| 1 | 5.798 / 4.742 / 2.233 / 2.071 / 6.309 / 9.035 | 137.67 / 308.91 | 3.478 / 4.839 / 1.621 / 2.321 / 4.235 / 3.557 | 134.45 / 306.06 | 6674 / 6713 |
| 2 | 5.523 / 3.391 / 5.615 / 3.296 / 6.775 / 10.077 | 140.42 / 308.14 | 5.349 / 3.317 / 3.675 / 2.004 / 2.140 / 5.044 | 135.70 / 296.14 | 6736 / 6798 |
| 3 | 3.350 / 5.160 / 1.629 / 2.495 / 4.725 / 5.768 | 132.69 / 284.44 | 3.534 / 4.688 / 1.684 / 1.792 / 3.734 / 3.351 | 135.31 / 306.53 | 6865 / 6913 |
| 4 | 6.956 / 6.556 / 1.624 / 5.079 / 4.120 / 6.632 | 131.58 / 303.52 | 4.759 / 2.838 / 1.200 / 2.024 / 4.433 / 3.613 | 135.53 / 304.72 | 7350 / 7419 |
| 5 | 5.377 / 3.421 / 3.745 / 2.796 / 2.510 / 6.830 | 133.16 / 285.17 | 3.216 / 4.401 / 1.566 / 2.439 / 4.387 / 4.062 | 134.84 / 299.00 | 7487 / 7548 |
| 6 | 4.735 / 2.843 / 1.255 / 4.073 / 2.358 / 5.070 | 138.31 / 307.62 | 5.202 / 3.476 / 3.554 / 2.109 / 2.730 / 5.423 | 142.03 / 308.14 | 7572 / 7620 |
| 7 | 5.010 / 3.360 / 3.372 / 2.159 / 2.167 / 4.957 | 134.19 / 307.66 | 4.652 / 2.795 / 1.233 / 4.191 / 2.267 / 5.715 | 141.27 / 307.27 | 7687 / 7727 |
| 8 | 4.639 / 2.874 / 1.264 / 2.063 / 6.236 / 5.040 | 134.23 / 309.80 | 4.907 / 2.902 / 3.339 / 2.072 / 2.167 / 4.783 | 135.62 / 298.16 | 7778 / 7813 |
| 9 | 3.584 / 4.924 / 1.644 / 2.169 / 4.109 / 3.410 | 133.38 / 283.70 | 4.903 / 3.503 / 3.520 / 2.219 / 2.126 / 4.853 | 133.80 / 296.23 | 8345 / 8384 |
| 10 | 5.507 / 5.106 / 1.835 / 2.352 / 4.502 / 4.070 | 141.97 / 306.42 | 4.867 / 2.885 / 3.185 / 1.884 / 2.115 / 5.018 | 141.20 / 306.66 | 8414 / 8448 |
| 11 | 4.983 / 2.938 / 3.212 / 2.216 / 2.467 / 5.305 | 133.00 / 295.27 | 5.290 / 4.463 / 2.632 / 2.486 / 4.227 / 4.081 | 134.67 / 308.39 | 8530 / 8580 |
| 12 | 4.888 / 5.166 / 1.922 / 2.158 / 4.240 / 4.114 | 139.84 / 307.88 | 3.894 / 4.663 / 1.645 / 2.018 / 3.878 / 4.237 | 134.25 / 310.03 | 8609 / 8666 |
| 13 | 5.470 / 4.137 / 3.909 / 2.124 / 2.242 / 5.669 | 133.02 / 298.73 | 5.547 / 5.268 / 1.663 / 2.435 / 2.438 / 6.017 | 135.19 / 295.67 | 8765 / 9235 |
| 14 | 5.207 / 3.300 / 3.389 / 2.066 / 2.167 / 4.909 | 134.41 / 307.89 | 4.756 / 4.337 / 1.865 / 2.033 / 2.176 / 5.381 | 133.78 / 307.84 | 9259 / 9315 |
| 15 | 5.036 / 3.272 / 3.582 / 1.952 / 2.040 / 5.241 | 133.83 / 295.25 | 5.086 / 2.972 / 3.391 / 1.891 / 2.089 / 5.846 | 134.95 / 300.78 | 9425 / 9468 |
| 16 | 5.161 / 3.137 / 3.516 / 2.064 / 2.131 / 6.130 | 141.38 / 311.88 | 5.310 / 4.926 / 1.537 / 2.230 / 6.968 / 5.598 | 139.89 / 309.78 | 9493 / 9546 |
| 17 | 5.001 / 5.274 / 1.727 / 1.815 / 3.903 / 4.231 | 133.69 / 299.17 | 4.901 / 3.242 / 2.341 / 5.379 / 2.457 / 9.195 | 139.38 / 308.30 | 9650 / 9709 |
| 18 | 4.928 / 3.708 / 3.675 / 1.970 / 2.148 / 5.075 | 135.98 / 307.81 | 5.522 / 3.324 / 1.699 / 5.803 / 2.399 / 6.936 | 133.72 / 307.59 | 9738 / 10190 |
| 19 | 4.990 / 4.972 / 1.654 / 2.161 / 6.285 / 5.441 | 137.69 / 311.69 | 5.220 / 4.917 / 1.356 / 1.741 / 2.003 / 4.958 | 140.22 / 308.23 | 10293 / 10337 |
| 20 | 4.919 / 3.290 / 3.437 / 2.321 / 3.023 / 5.274 | 134.45 / 284.19 | 4.936 / 3.166 / 3.071 / 2.148 / 2.665 / 5.168 | 137.95 / 310.55 | 10366 / 10404 |
