# Release typing with the completion fixes on main after #384

Measured on December 20, 2026 (UTC+8). The [release gate](../release-performance.md)
requires keystroke-to-screen latency strictly below 16 ms and blocks any
typing regression. **The gate remains open.** These tests time programmatic
input through a scheduled SwiftUI update and layout. They do not measure
the delay from a physical key press to a visible pixel or suggestion.

## Delivery build

Main is `7746177f`, with the native source cache from #384. Original is
GitHub's `99f83c90` test merge of Main and the reviewed `f9220465`.
Final is `735b99bd905a2e6d8a0875507d9cac4cccfad196`.
All three used the same 1 MiB fixture and hosted test code.

In the three-build run, Final was slower than Main for ordinary input
in 8 of 12 blocks (+0.08950 ms) and for automatic pairing in 7 of 12
(+0.13400 ms). The median change in the slowest marked update was
−0.01350 ms. All three paths stayed under 16 ms in this run. The worst
marked update on Final was 6.863 ms, compared with 6.202 ms on Main.
On ordinary input, the first-iteration difference from Main was
+0.19550 ms, compared with +0.06950 ms over the next seven iterations.
The same breakdown against Original was +0.30400 and +0.01350 ms.

In the separately scheduled 24-pair comparison with Main, all three
median differences favored Final. Ordinary input was 0.10150 ms faster
by this measure. The ordinary and marked maxima were higher by 0.896
and 0.410 ms, respectively. Pairing results varied with launch order.
Its paired change was −0.37175 ms when Final ran first and −0.00325 ms
when Main ran first. The pooled median for pairing was slightly higher
on Final even though the median within-pair change was negative. These
statistics weight observations differently.

The ordinary and pairing differences changed direction between runs.
The results do not establish a repeatable slowdown or rule out a
regression. Keep the physical typing check open, including Zhuyin
composition and typing while suggestions are visible.

Each build column gives the median, nearest-rank p95 and maximum in ms
over 96 iterations. A marked sample is the slowest marked-text update
in one iteration. For each block, subtract the control's median of eight
iterations from the candidate's median. The final columns give the
median of those differences and the number of slower blocks. The second
table compares the candidate with Main using the first iteration of each
launch, then the median of the next seven. The range includes all block
differences from the first table.

| Hosted edit | Main | Original | Final | Final − Main | Final − Original |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 4.9135 / 5.705 / 6.015 | 4.8805 / 5.848 / 6.052 | 4.9340 / 5.707 / 6.029 | +0.08950 (8/12) | +0.07825 (9/12) |
| Automatic pair | 1.9135 / 3.604 / 3.819 | 1.8945 / 3.729 / 4.339 | 2.0020 / 3.740 / 3.942 | +0.13400 (7/12) | +0.04475 (6/12) |
| Slowest marked update | 4.5920 / 5.875 / 6.202 | 4.3855 / 5.748 / 6.021 | 4.5770 / 5.565 / 6.863 | -0.01350 (5/12) | +0.07850 (7/12) |

| Hosted edit | First iteration | Remaining seven | Full block range |
| --- | ---: | ---: | ---: |
| Ordinary insertion | +0.19550 | +0.06950 | -0.46450 to +0.84050 |
| Automatic pair | -0.11700 | +0.17300 | -1.17050 to +1.04850 |
| Slowest marked update | -0.49900 | -0.01650 | -0.58900 to +0.32500 |

Main, Original and Final each passed 96 of 96 hosted iterations.
The slowest times across 700 editing decisions per build were
0.201, 0.189, 0.191 ms, respectively. The run had one-minute load of 2.809–7.877 and 62–89% idle CPU at launch.

See [build inputs](../evidence/2026-12-20-completion-presentation/builds.tsv), [launch order and load](../evidence/2026-12-20-completion-presentation/launches.tsv), [all 288 hosted samples](../evidence/2026-12-20-completion-presentation/samples.tsv), [decision results](../evidence/2026-12-20-completion-presentation/decisions.tsv).

## Direct comparison of Final and Main

Before timing Final, we fixed the same 24-pair schedule used in the
earlier direct comparison. Each build ran first in 12 pairs. Each
launch contributed eight iterations. The columns give the median, p95
and maximum in ms. Differences use the paired block medians.

| Hosted edit | Main | Final | Final − Main | Slower pairs |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 4.9780 / 5.806 / 6.619 | 4.8310 / 5.712 / 7.515 | -0.10150 | 7/24 |
| Automatic pair | 2.0510 / 3.936 / 5.206 | 2.0675 / 3.817 / 4.596 | -0.14475 | 10/24 |
| Slowest marked update | 4.8060 / 6.084 / 7.024 | 4.6480 / 6.088 / 7.434 | -0.21400 | 7/24 |

| Hosted edit | First iteration | Remaining seven | Final ran first | Main ran first |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | +0.01050 | -0.06600 | -0.20725 | -0.05225 |
| Automatic pair | +0.01550 | -0.18900 | -0.37175 | -0.00325 |
| Slowest marked update | +0.13250 | -0.27900 | -0.31150 | -0.17450 |

Main passed 192/192 and Final passed 192/192.
One-minute load was 2.974–7.706 and CPU idle time was 55–89% at launch.
The two starts in a pair were 17.0 to 27.0 seconds apart.
All 24 pairs also met the 30-second limit for the timing sensitivity check.

See [all 48 launch records](../evidence/2026-12-20-completion-presentation/final-direct-launches.tsv)
and [384 hosted samples](../evidence/2026-12-20-completion-presentation/final-direct-samples.tsv).

## Earlier revision

Initial is the first integration of the fixes at `4148601d`. Its temporary
build revision `43d024b4` has the same Git tree. A cross-check with the
sibling branches found an idle request in the plain STTextView fallback
when the delegate never ran. Final releases that request and adds tests,
including the shared opt-in Zhuyin case. The app uses MarkdownSTTextView,
which already owned presentation in Initial. We reran the three-build
comparison with Final and kept both earlier trials below.

| Hosted edit | Main | Original | Initial | Initial − Main | Initial − Original |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 4.8805 / 5.620 / 5.842 | 4.8930 / 5.494 / 6.105 | 4.8135 / 5.466 / 5.805 | -0.06350 (5/12) | -0.11025 (1/12) |
| Automatic pair | 1.9780 / 3.720 / 4.374 | 2.3900 / 3.828 / 11.127 | 2.0785 / 3.900 / 4.229 | +0.39200 (9/12) | +0.27175 (9/12) |
| Slowest marked update | 4.5650 / 5.759 / 6.438 | 4.6470 / 5.962 / 7.013 | 4.5735 / 5.925 / 6.537 | +0.12850 (7/12) | -0.08200 (5/12) |

| Hosted edit | First iteration | Remaining seven | Full block range |
| --- | ---: | ---: | ---: |
| Ordinary insertion | -0.27550 | -0.01450 | -0.80550 to +0.42900 |
| Automatic pair | +1.38350 | +0.08650 | -0.49200 to +1.24750 |
| Slowest marked update | -0.03450 | +0.31800 | -0.62200 to +0.83300 |

Main, Original and Initial each passed 96 of 96 hosted iterations. Their slowest editing decisions were 0.213, 0.205, 0.247 ms.
The run had one-minute load of 4.634–7.999 and 54–76% idle CPU at launch.

See [build inputs](../evidence/2026-12-20-completion-presentation/initial-builds.tsv), [launch order and load](../evidence/2026-12-20-completion-presentation/initial-launches.tsv), [all 288 hosted samples](../evidence/2026-12-20-completion-presentation/initial-samples.tsv), [decision results](../evidence/2026-12-20-completion-presentation/initial-decisions.tsv).

Before this continuous run, a session stopped after the three decision
launches and eight hosted iterations of Initial. The interruption lasted
more than ten hours, so the entire schedule restarted with the same
binaries. The [interrupted results](../evidence/2026-12-20-completion-presentation/interrupted.tsv)
are separate. All four launches passed.

## Direct comparison of Initial and Main

Automatic pairing was slower on Initial in four of the first five blocks.
We then set the schedule for a separate two-build comparison, before
the three-build run finished. Each build
ran 24 times with eight hosted iterations per launch. Main passed
192/192 and Initial passed 192/192. Each build column again gives the median,
p95 and maximum in ms. Paired differences use the 24 block medians.

| Hosted edit | Main | Initial | Initial − Main (ms) | Slower blocks |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 4.8185 / 5.493 / 5.917 | 4.8830 / 5.635 / 6.186 | -0.02675 | 12/24 |
| Automatic pair | 2.0430 / 3.712 / 4.246 | 1.9540 / 3.926 / 7.912 | -0.01375 | 10/24 |
| Slowest marked update | 4.5565 / 5.995 / 7.923 | 4.5655 / 5.757 / 7.183 | +0.09400 | 13/24 |

The following median changes in ms split the sample by iteration
within each process and by which build ran first in the block.

| Hosted edit | First iteration | Remaining seven | Initial ran first | Main ran first |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | -0.04500 | +0.03000 | -0.08725 | -0.02675 |
| Automatic pair | -0.11700 | +0.05550 | -0.18125 | -0.01375 |
| Slowest marked update | +0.10400 | +0.02550 | +0.26700 | -0.04050 |

We reused the binaries, launch checks, minimum interval and load limits
listed below. Shuffle 12 copies of `[(Main, Initial), (Initial, Main)]`
with a fresh `random.Random(395)`. The pre-launch one-minute load
ranged from 5.565 to 7.972 with 52–75% idle CPU.
[All 48 launches](../evidence/2026-12-20-completion-presentation/direct-launches.tsv)
and [384 hosted samples](../evidence/2026-12-20-completion-presentation/direct-samples.tsv)
are separate from the three-build comparison.

The launcher paused once after 80 seconds of high load. It resumed
with the next scheduled launch. Within the 24 pairs, the two launch starts were
17.0 to 715.8 seconds apart. All pairs count in the tables.
As an additional check on the effect of that pause, the 21 pairs
starting within 30 seconds of each other had median changes of
-0.06000, -0.02600, +0.13200 ms for ordinary, paired and marked edits respectively.
This subset was defined after the first pause.

## Cost of checking a short line

The public editor test inserts at offset zero. To exercise the rest of
the bounded check, we also isolated the prefix routines from Original
and Initial in a Swift program built with `swiftc -O`. Both read a shared
`NSTextStorage` at the end of the line and call the unchanged
`CompletionEngine.typingExtendsFenceInfo` with `a`. Only Initial passes
`requiringFence: true`. This measures the fence trigger alone.

Use an empty line, `readme.m`, 32 copies of `字`, 64 and 65 copies of
`x`, four spaces followed by `normal text`, and three backticks followed
by `sw`. Warm each case with 160 calls per version, rotate the input
order once per block, and run 12 blocks of 4,096 calls per version per
input. Alternate which version runs first. Divide elapsed nanoseconds
by 4,096 and take the median over blocks. The final column is the median
of within-block differences. See [raw timings](../evidence/2026-12-20-completion-presentation/prefix.tsv).

| Prefix | Original (ns) | Initial (ns) | Initial − Original (ns) |
| --- | ---: | ---: | ---: |
| Empty line | 221.8 | 123.5 | -97.9 |
| 8 ASCII units | 540.6 | 291.4 | -244.9 |
| 32 CJK units | 1783.7 | 671.5 | -1109.2 |
| 64 ASCII units | 1809.6 | 1178.8 | -626.8 |
| 65 ASCII units | 1167.8 | 1167.1 | -5.7 |
| Indented prose | 1030.2 | 473.8 | -553.6 |
| Fence and `sw` | 604.1 | 662.8 | +57.4 |

The early check avoided extracting ordinary prefixes. The real fence
case paid for the extra marker check. In a separate comparison of
11,340 prefixes and eight keys each, all 90,720 trigger decisions
agreed. The number of prefix extractions fell from 8,600 to 1,174 in
this synthetic mix. The generic prefix API still returned exactly the original
results. Neither experiment measures heap allocations or end-to-end
keystroke latency.

## Build identity and procedure

- The machine was an 8-core M1 Pro MacBook Pro with 16 GiB of RAM,
  macOS 27 (26A428) and Xcode 27 (27A5194q). All builds used the same
  project path, pinned packages, arm64 and Release with testability enabled.
- The production manifest for Final is
  `1ae447854d93dea640496aa8e595591eb7b8ea093b09d8c2f87dd6a2998dc08a`.
  In the data files, `main` denotes Main, `candidate` denotes Original,
  and `fixed` denotes the revision being compared with both controls.
  The prefix test uses Initial. Each direct trial uses the same binaries
  as its corresponding three-build trial.
- In a build with all performance tests, the file-open test reads
  `editor.isEditable` through a Swift getter in the revised editor.
  The resulting test instruction hashes differed, so we did not time
  those bundles. For the measurements, all builds excluded only
  `AppBackedEditorPerformanceTests+FileOpen.swift`. Each app's arm64
  `__TEXT,__text` matched its own unfiltered build. The controlled test
  code, fixture and original and adjusted launch plans matched across
  revisions. Both control builds were reused unchanged for the final run.
- In `Fixtures/large-1mb.md`, the public editor test inserts `a` at
  offset zero, types `(` to create a pair and performs synthetic marked
  updates. The source has the fixture prefixed with `AoldB`. Timing starts
  before the edit and ends after a yield and layout. Each measurement
  verifies that the SwiftUI update generation advanced. The decision test
  exercises the editing rules directly.
  Eight separate tests passed with macOS Zhuyin enabled, including a
  sequence that begins with a visible language list. These checks did
  not time the input method.
- For each three-build run, repeat the six permutations of Main, Original
  and the selected revision twice, then shuffle the 12 blocks with Python
  `random.Random(395)`. Start launches at least 15 seconds apart, with
  one-minute system load at most 8 and two consecutive one-second readings
  of at least 50% idle CPU. This shared machine could get busier during a
  test. The measurements include every sample from each completed schedule.
- For the direct trials, use the same load checks and minimum spacing.
  Repeat the orders Main first and revised build first 12 times each and
  shuffle with the same seed. Report each trial separately.
- Reuse the [production manifest and direct executable launch procedure](2026-12-16-queued-completion.md).
  Use `make generate` then the following build command per checkout. Archive
  the products for each arm before switching revisions.

```sh
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  -clonedSourcePackagesDirPath "$packages" -derivedDataPath "$buildData" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 3 \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO \
  DEBUG_INFORMATION_FORMAT=dwarf EXCLUDED_SOURCE_FILE_NAMES=AppBackedEditorPerformanceTests+FileOpen.swift \
  build-for-testing
```

Restore each archive to the same launch directory. Verify its app,
test executable, arm64 instructions, test plan and fixture before every
launch. Run `PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget`
once per arm with the command below, replacing the selector and omitting
`-test-iterations 8`. Then run the hosted test in the recorded order.

```sh
xcodebuild -xctestrun "$spec" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$runData" -test-iterations 8 \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```
