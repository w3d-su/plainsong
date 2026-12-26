# Release typing when a colon closes completion

Measured December 20–21, 2026 (UTC+8). **The [typing gate](../release-performance.md) remains
open.** It requires physical keystroke-to-screen latency below 16 ms and no regression. These
tests time programmatic input through layout. They cannot determine when a key press becomes
visible.

Main is `7746177f`. Reviewed is PR #395 at `05aa5125`. Fixed is the local snapshot `22e1c7f7`.
See [reproduction](#reproduction) for full revisions and source verification.

- With suggestions visible, Fixed kept the literal colon and inserted one newline on Return in
  all 48 trials. Reviewed inserted a heart in all 48.
- Closing the list immediately after it appeared took at least 16 ms through layout on 26 of 48
  Fixed edits and 27 of 48 Main edits. **YAML p95 rose from 18.76 to 25.38 ms.**
- In 24 pairs against Main, the median change was +0.00050 ms for a letter, −0.39225 ms for a
  pair and +0.15200 ms for the slowest marked update. Results varied by schedule and launch order.

## Reading the comparisons

Each build column gives the pooled median / nearest-rank p95 / maximum in ms. For each block,
subtract the baseline median from the Fixed median. The reported difference is the median of
those changes. Positive means Fixed took longer. Parentheses after a difference count slower
blocks. Pooled statistics weight individual edits and may move in the opposite direction.

Iteration columns repeat the paired calculation for the first iteration and the remaining
iterations within each process. Central ranges give ordered block differences, using all six
for the colon test, ranks 3–10 of 12 for three-build comparisons and 7–18 of 24 for the direct
comparison.

All four primary schedules used the [1 MiB fixture](../../Fixtures/large-1mb.md). A common
test lock serialized builds and trials. Within each schedule starts were at least 15 seconds
apart, with one-minute load at most 8 and two successive one-second readings of at least 50%
CPU idle. Load could change after launch. All observations are included. The
[additional tests](#additional-tests-of-a-visible-list) used different load conditions.

## Closing a visible suggestion list

For emoji, start with `:smile` on the first line. For YAML, start with the key `title` inside
a closed frontmatter block. Append the fixture in both cases. Open suggestions with
Control-Space, confirm the child window is visible and immediately insert `:`. Time
`insertText` and the full interval through the scheduled update and layout. Outside the timed
interval check popup visibility, verify the session text, wait 100 ms, check again and
dispatch Return as an AppKit key event.

Each of the six blocks uses a different ordering of the three builds. Each process runs four
iterations, emoji then YAML. The first two counts track visible popups. A literal success
requires a colon and exactly one newline in the full text. An acceptance changes the recent
completion IDs. The view must agree with the session.

| Context | Build | At layout | After 100 ms | Literal and newline | Heart | Accepted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Emoji | Main | 0 | 0 | 24 | 0 | 0 |
| Emoji | Reviewed | 24 | 24 | 0 | 24 | 24 |
| Emoji | Fixed | 0 | 0 | 24 | 0 | 0 |
| YAML | Main | 0 | 0 | 24 | 0 | 0 |
| YAML | Reviewed | 24 | 24 | 0 | 24 | 24 |
| YAML | Fixed | 0 | 0 | 24 | 0 | 0 |

Reviewed failed all 24 XCTest iterations, with two unwanted acceptances per iteration. All 48
iterations on Main and Fixed passed. There were no other failures. EditorKit separately tests
a pending lookup after `:sm` and checks both Return and Tab.

### Timing of the closing colon

First-to-last launches within a block were 34.07–60.80 seconds apart. Reviewed kept the popup
open and accepted the wrong suggestion. Its results include no successful dismissals.

| Edit | Main | Reviewed | Fixed | Fixed − Main | Fixed − Reviewed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Emoji handler | 11.8530 / 29.6630 / 36.5155 | 1.1301 / 1.6130 / 1.6408 | 11.0822 / 22.0900 / 24.9808 | -4.31310 (2/6) | +7.01403 (6/6) |
| Emoji through layout | 18.3753 / 33.8272 / 40.4442 | 3.5286 / 5.3135 / 8.5095 | 17.9641 / 29.0915 / 33.1785 | +0.31931 (3/6) | +12.97885 (6/6) |
| YAML handler | 12.4007 / 14.6315 / 14.9421 | 1.1769 / 1.3062 / 1.3250 | 12.0997 / 21.4325 / 21.6048 | +0.49675 (4/6) | +10.75219 (6/6) |
| YAML through layout | 16.2109 / 18.7607 / 18.8090 | 3.6331 / 7.7973 / 8.0277 | 16.2043 / 25.3782 / 25.6225 | +1.70751 (4/6) | +11.97386 (5/6) |

| Edit | Baseline | Iteration 1 | Iterations 2–4 | Central block range |
| --- | ---: | ---: | ---: | ---: |
| Emoji handler | Main | -9.89731 | -0.26687 | -7.27819 to +6.62788 |
| Emoji handler | Reviewed | +0.67054 | +11.40354 | +5.33262 to +13.77719 |
| Emoji through layout | Main | -10.49433 | +0.97450 | -10.69483 to +6.71460 |
| Emoji through layout | Reviewed | +13.95354 | +14.17073 | +9.96027 to +17.38144 |
| YAML handler | Main | +2.51281 | -0.00400 | -6.18450 to +4.48238 |
| YAML handler | Reviewed | +14.96075 | +9.95238 | +0.45129 to +16.03446 |
| YAML through layout | Main | +2.79550 | +0.80117 | -7.67250 to +4.82221 |
| YAML through layout | Reviewed | +15.03177 | +11.64083 | -0.09979 to +18.07833 |

On Fixed, 6 emoji and 5 YAML handlers reached 16 ms. Through layout, 14 emoji and 12 YAML
edits reached 16 ms, out of 24 per context. The corresponding Main counts were 7 and 0 for
handlers, then 13 and 14 through layout.

YAML was slower on Fixed in four of six blocks. Its maximum rose from 18.8090 to 25.6225 ms.
Emoji p95 and maximum both fell. For emoji the first iteration favored Fixed by 10.49433 ms
while iterations two through four favored Main by 0.97450 ms.

See [test extension](../evidence/2026-12-20-completion-colons/CompletionColonProbe.swift),
[builds](../evidence/2026-12-20-completion-colons/colon-builds.tsv),
[launches](../evidence/2026-12-20-completion-colons/colon-launches.tsv) and
[edit outcomes and timings](../evidence/2026-12-20-completion-colons/colon-samples.tsv).

## Three builds on the same 1 MiB document

All 288 hosted iterations passed, 96 per build. Ordinary insertion was slower on Fixed than
Main in 10 of 12 blocks (+0.19725 ms). Grouping by which build ran first gave positive
differences in all three groups, each based on four blocks. Compared with Reviewed the
increase was +0.02825 ms, with six slower blocks. Fixed had the highest marked maximum despite
a lower paired median.

| Edit | Main | Reviewed | Fixed | Fixed − Main | Fixed − Reviewed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Insert a letter | 4.6585 / 5.6860 / 6.3300 | 4.8455 / 5.6060 / 5.8800 | 4.9775 / 5.6550 / 6.0760 | +0.19725 (10/12) | +0.02825 (6/12) |
| Insert a pair | 2.1590 / 3.9380 / 4.1660 | 2.1930 / 3.8010 / 4.4110 | 2.5440 / 3.9880 / 4.2090 | +0.15000 (7/12) | -0.10800 (5/12) |
| Slowest marked update | 4.6120 / 5.8000 / 6.2150 | 4.6495 / 5.6180 / 6.0800 | 4.4915 / 5.8560 / 7.0880 | -0.06475 (5/12) | -0.17525 (3/12) |

| Edit | Baseline | Iteration 1 | Iterations 2–8 | Central block range |
| --- | ---: | ---: | ---: | ---: |
| Insert a letter | Main | +0.14250 | +0.29050 | +0.12200 to +0.40850 |
| Insert a letter | Reviewed | +0.25000 | +0.08300 | -0.51400 to +0.28950 |
| Insert a pair | Main | +0.06700 | +0.22650 | -0.77600 to +0.52650 |
| Insert a pair | Reviewed | +0.62400 | -0.30450 | -0.91600 to +0.86350 |
| Slowest marked update | Main | -0.11650 | +0.05000 | -0.54350 to +0.24250 |
| Slowest marked update | Reviewed | +0.81100 | -0.33700 | -0.60950 to +0.47550 |

The separate typing decision test passed 700 operations per build. The largest reported values
were 0.257 ms on Main, 0.246 ms on Reviewed and 0.287 ms on Fixed (MDX tag trigger). This test
excludes the remaining editor work.

See [builds](../evidence/2026-12-20-completion-colons/builds.tsv),
[launch order](../evidence/2026-12-20-completion-colons/launches.tsv),
[decision maxima](../evidence/2026-12-20-completion-colons/decisions.tsv) and
[hosted samples](../evidence/2026-12-20-completion-colons/samples.tsv).

## Direct comparison with Main

The same uninstrumented binaries passed 192 iterations each across 24 pairs. Marked updates
were slower on Fixed in 15 pairs, even though the pooled p95 and maximum were lower. Ordinary
insertion and pairing both had higher maxima.

| Edit | Main | Fixed | Fixed − Main |
| --- | ---: | ---: | ---: |
| Insert a letter | 4.8985 / 5.7740 / 6.3320 | 4.8445 / 5.5470 / 6.3960 | +0.00050 (12/24) |
| Insert a pair | 2.3365 / 3.7820 / 4.0270 | 1.8890 / 3.7720 / 4.1610 | -0.39225 (8/24) |
| Slowest marked update | 4.3105 / 5.8630 / 8.0870 | 4.4615 / 5.7820 / 6.3320 | +0.15200 (15/24) |

| Edit | Baseline | Iteration 1 | Iterations 2–8 | Central block range |
| --- | ---: | ---: | ---: | ---: |
| Insert a letter | Main | -0.12800 | -0.02800 | -0.15950 to +0.10800 |
| Insert a pair | Main | -0.20250 | -0.32000 | -0.71450 to +0.00700 |
| Slowest marked update | Main | -0.00150 | +0.07800 | -0.35250 to +0.31400 |

| Edit | Main first, 12 pairs | Fixed first, 12 pairs | Starts within 30 s, 21 pairs |
| --- | ---: | ---: | ---: |
| Insert a letter | -0.10850 | +0.00675 | +0.00450 |
| Insert a pair | -0.02400 | -0.61125 | -0.41150 |
| Slowest marked update | +0.20075 | -0.10700 | +0.14200 |

The last table checks for launch order and long gaps. In pairs 2, 14 and 15, start times
differed by 47.14, 600.12 and 47.13 seconds respectively. The full result includes all three.
Load and lock waits separated pairs 13 and 14 by more than three hours. The median ordinary
insertion difference was +0.01800 ms for the first 13 pairs and −0.09675 ms for the last 10.
During the pause, editing a running shell script caused a launcher error before the next test
started. All 26 existing launch records and output hashes were verified before resuming at
pair 14.

See [direct launches](../evidence/2026-12-20-completion-colons/direct-launches.tsv) and
[samples](../evidence/2026-12-20-completion-colons/direct-samples.tsv).

## Time inside the hosted update

An instrumented run reversed the original launch order. All 288 iterations passed. Each of
1,728 operation totals matched the sum of three intervals in nanoseconds. Each ordinary and
pair total and the largest of four marked operations matched the reported values to within
0.0005 ms.

| Edit | Main | Reviewed | Fixed | Fixed − Main | Fixed − Reviewed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Insert a letter | 4.8752 / 5.9034 / 6.2436 | 4.9067 / 5.6800 / 5.8840 | 4.8755 / 5.5349 / 6.3433 | +0.13899 (7/12) | -0.06902 (3/12) |
| Insert a pair | 2.0185 / 3.8216 / 5.2235 | 1.8676 / 3.9413 / 4.0735 | 2.0024 / 3.7643 / 4.2300 | -0.01322 (6/12) | +0.02310 (7/12) |
| Slowest marked update | 4.6396 / 5.7185 / 6.3669 | 4.4269 / 5.9554 / 6.9359 | 4.4516 / 5.9106 / 6.2336 | -0.13409 (3/12) | +0.13031 (7/12) |

The next two tables break down **ordinary insertion**. Its paired change from Main was
+0.13899 ms overall and +0.02362 ms inside the handler. Both differences were negative against
Reviewed. This workload has no open list or rejected edit. It cannot isolate the cost of
changing either behavior.

| Edit | Main | Reviewed | Fixed | Fixed − Main | Fixed − Reviewed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Handler | 1.8740 / 2.4871 / 2.7134 | 1.9097 / 2.2878 / 2.6093 | 1.8914 / 2.3975 / 2.4706 | +0.02362 (9/12) | -0.01928 (4/12) |
| Yield and resume | 3.0201 / 3.6342 / 3.9145 | 3.0104 / 3.6023 / 3.7957 | 2.9187 / 3.5806 / 4.2679 | +0.09096 (7/12) | -0.03240 (5/12) |
| Layout after resume | 0.0127 / 1.4046 / 1.4464 | 0.0116 / 1.3329 / 1.4695 | 0.0127 / 1.3325 / 1.5828 | +0.00053 (7/12) | +0.00155 (8/12) |
| Total | 4.8752 / 5.9034 / 6.2436 | 4.9067 / 5.6800 / 5.8840 | 4.8755 / 5.5349 / 6.3433 | +0.13899 (7/12) | -0.06902 (3/12) |

| Edit | Baseline | Iteration 1 | Iterations 2–8 | Central block range |
| --- | ---: | ---: | ---: | ---: |
| Handler | Main | -0.02329 | +0.00910 | -0.05227 to +0.07338 |
| Handler | Reviewed | -0.00815 | -0.01677 | -0.05262 to +0.02802 |
| Yield and resume | Main | -0.12677 | -0.09840 | -0.59785 to +0.31994 |
| Yield and resume | Reviewed | -0.04746 | -0.02029 | -0.22610 to +0.10160 |
| Layout after resume | Main | +0.00548 | -0.00065 | -0.00235 to +0.00440 |
| Layout after resume | Reviewed | +0.00396 | +0.00069 | -0.00077 to +0.00560 |
| Total | Main | -0.24360 | -0.04546 | -0.77794 to +0.39777 |
| Total | Reviewed | +0.02040 | -0.13485 | -0.18610 to +0.12160 |

The yield interval includes work and scheduling delay before resumption, potentially including
layout. The last interval measures the remaining explicit layout call. Medians of individual
intervals need not sum to the median total. Extra timing and logging between edits make this
an exploratory repeat.

Block 10 spanned 1,905.87 seconds as load rose and the test lock was released. The other 11
spanned at most one minute each. All 12 are included. Restricting the comparison with Main to
the shorter blocks gives +0.13802 ms (6/11) for ordinary input, +0.01490 ms (6/11) for pairs
and −0.13927 ms (3/11) for marked updates.

See [instrumented builds](../evidence/2026-12-20-completion-colons/stage-builds.tsv),
[launch times](../evidence/2026-12-20-completion-colons/stage-launches.tsv),
[operation timings](../evidence/2026-12-20-completion-colons/stage-samples.tsv) and
[test changes](../evidence/2026-12-20-completion-colons/stages.patch).

## Additional tests of a visible list

The [510 additional edits](../evidence/2026-12-20-completion-colons/supplemental-colons.tsv)
are separate from the primary comparisons. The first 14 cover detector diagnosis and initial
behavior checks. The rest are exploratory follow-ups on the same machine and fixture. Block
and position numbers are local to each experiment. `waitMs` gives the measured delay before
timing. `setupMs` gives the part of the handler spent on the explicit window operation,
including timing overhead. `na` indicates no measurement.

### Initial checks

An initial detector required the popup menu level and failed before any colon was entered. A
diagnostic on Fixed confirmed two visible child windows at level 0. With extra waiting and
logging, emoji and YAML took 30.487791 and 7.334833 ms through layout. Both preserved the
colon.

Using the final detector, two iterations per build ran once in Main, Reviewed, Fixed order
with starting loads of 15.63, 14.62 and 13.45. Reviewed inserted four hearts. Main and Fixed
inserted none. One Main and all four Fixed edits reached 16 ms through layout, with a Fixed
maximum of 43.1935 ms. The load and fixed launch order limit interpretation.

### Launch order and time since the popup appeared

Repeat the six orders using the same idle and spacing checks without an upper load limit. Then
reverse the 18 launches and wait 100 ms after detecting the window, checking visibility again
before starting the timer. Each experiment used identical test instructions across builds. The
wait changed only the test. No extra load was injected.

In both experiments Main and Fixed each preserved all 48 colons and newlines. Reviewed
accepted a heart every time. Counts in the build columns give edits at or above 16 ms through
layout.

| Wait | Context | Main | Reviewed | Fixed | Fixed − Main |
| --- | --- | ---: | ---: | ---: | ---: |
| Immediate | Emoji | 19.6038 / 41.4676 / 42.5506 (13/24) | 3.6077 / 5.5282 / 8.4892 (0/24) | 18.8955 / 34.9177 / 35.2676 (16/24) | -0.97668 (3/6) |
| Immediate | YAML | 16.1808 / 24.1772 / 32.5442 (13/24) | 3.4652 / 7.7853 / 8.3456 (0/24) | 18.6934 / 26.3448 / 28.3733 (20/24) | +2.05492 (5/6) |
| 100 ms | Emoji | 7.6932 / 25.1256 / 27.0504 (6/24) | 4.4242 / 5.2870 / 8.2522 (0/24) | 7.0639 / 29.6064 / 30.6672 (6/24) | -0.66531 (1/6) |
| 100 ms | YAML | 6.3421 / 10.3647 / 12.6795 (0/24) | 3.7321 / 9.6555 / 17.3963 (1/24) | 5.8535 / 10.2065 / 11.2489 (0/24) | -0.45159 (3/6) |

Starting loads were 12.64–21.58 for immediate input and 9.02–19.26 with the wait. Immediate
input reached 16 ms on 36 of 48 Fixed edits and 26 of 48 Main edits. YAML favored Main in five
blocks.

After waiting 100.06–107.40 ms, only the first edit in each process reached 16 ms, six times
per build for Main and Fixed. Those first edits were always emoji, with medians of 23.05 and
24.52 ms respectively. The next 42 edits per build were all below 16 ms.

Repeating the wait on Fixed with YAML first gave the same pattern. All six first edits reached
16 ms (median 22.71 ms). The other 42 stayed below. On Fixed the median time after the first
handler returned was 18.25 ms with emoji first and 18.86 ms with YAML first. How often this
delay occurs in a running editor remains unknown.

### Closing the window

Three single-process probes on Fixed began at loads of 17.71, 14.61 and 16.30. In each one,
run emoji then YAML for each condition. Rotate four conditions through all four positions. For
the second and third probes also repeat the rotations in reverse. All 160 edits preserved the
colon and newline. No suggestions were accepted.

| Probe | Condition | Median handler | Median through layout | ≥16 ms through layout |
| --- | --- | ---: | ---: | ---: |
| `close-cost` | Immediate | 12.864 | 18.302 | 7/8 |
| `close-cost` | Cancel explicitly, then insert | 13.231 | 17.530 | 8/8 |
| `close-cost` | Disable animation after showing | 13.186 | 18.410 | 5/8 |
| `close-cost` | Wait 200 ms | 2.014 | 5.990 | 0/8 |
| `window-timing` | Immediate | 12.738 | 17.677 | 11/16 |
| `window-timing` | Disable animation before attaching | 12.344 | 17.549 | 12/16 |
| `window-timing` | Wait 33 ms | 2.070 | 6.310 | 0/16 |
| `window-timing` | Wait 67 ms | 2.974 | 6.647 | 0/16 |
| `close-path` | Immediate | 13.355 | 18.863 | 13/16 |
| `close-path` | Close child first | 13.053 | 18.048 | 11/16 |
| `close-path` | Detach child first | 13.269 | 17.972 | 10/16 |
| `close-path` | Order child out first | 12.621 | 17.210 | 11/16 |

The explicit condition timed `cancelComplete(nil)` inside the handler before inserting the
colon. Median cancellation took 12.027 ms and the median remainder took 1.179 ms. Other probes
changed the test setup or performed the named window action inside the interval. Neither
disabling animation nor reordering window operations reliably brought immediate input under
budget. The editor adds no artificial wait.

## Reproduction

The machine was an M1 Pro MacBook Pro with 8 CPU cores and 16 GiB of RAM, running macOS 27.0
(26A428), Xcode 27.0 (27A5194q) and Swift 6.4. Each revision used the same checkout path,
pinned dependencies, arm64 Release configuration and testability settings. The fixture was
[Fixtures/large-1mb.md](../../Fixtures/large-1mb.md).

| Data label | Revision | Contents |
| --- | --- | --- |
| `main` | `7746177f6fc6df51b08a5518ccba12cd392adfb6` | Main at review |
| `reviewed` | `05aa5125992204b7b82c66ae4a43f09eca94b98b` | PR #395 before this review fix |
| `fixed` | `22e1c7f733edfb69d315c2a889435405c1a1c19e` | Local build with the colon, publication, window, MDX and iOS fixes |

Local snapshot IDs may be absent from a remote checkout. Compare the following input digest to
identify matching production and performance sources. Fixed produced
`26c92587cd303cfb5b71280636b37b9e225ed8b256484dbd541197d480d080d8`. A later change to the
order of waits in a regression test (`27e5fa14`) left these inputs unchanged. Main advanced to
`5afbfd3f` with the same inputs as `7746177f`. Local merge simulations against the newer base
preserved the respective digests of Reviewed and Fixed. Reviewed matches the source inputs of
`735b99bd` from the [earlier study](2026-12-20-completion-presentation.md). Instruction hashes
differed between studies, so all comparisons here use new builds.

```sh
git ls-tree -r HEAD -- App Packages PerformanceTests Fixtures project.yml Package.resolved \
  | grep -v '/Tests/' | shasum -a 256
```

Run `make generate` at each revision. Use the same package cache (`$packages`) and derived
data directory (`$buildData`) for all three builds. Exclude the file-open test to keep the
test instructions identical.

```sh
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  -clonedSourcePackagesDirPath "$packages" -derivedDataPath "$buildData" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 3 \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO \
  DEBUG_INFORMATION_FORMAT=dwarf EXCLUDED_SOURCE_FILE_NAMES=AppBackedEditorPerformanceTests+FileOpen.swift \
  build-for-testing
```

Archive each build. Set `$spec` to the direct test plan and `$runData` to the derived data
directory for test execution. Use the
[direct executable launch procedure](2026-12-16-queued-completion.md) and restore one archive
at a time to a common directory. Before each launch verify the app executable, XCTest
executable, test instructions, fixture and both launch plans against the build records. Hash
the arm64 instruction dump with the following command.

```sh
xcrun otool -arch arm64 -X -s __TEXT __text "$binary" | shasum -a 256
```

For a second check on each thin arm64 binary, read the offset and size of the `__TEXT,__text`
section from `xcrun otool -l` and compare the bytes in that range. Within each experiment the
three test bundles had identical instructions. For each revision, adding the test probes left
the app instructions unchanged. The build tables report the dump hashes and whole executable
hashes.

```sh
xcodebuild -xctestrun "$spec" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$runData" -test-iterations 8 \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```

The hosted workload begins with `AoldB` before the fixture, reconciles stale composition, then
inserts `a` at offset zero, types `(` to form a pair and performs marked-text updates. Each
interval runs through a yield and layout, with an assertion that the SwiftUI update generation
advanced. The marked value is the slowest update in that iteration. For the separate decision
test use `PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget` and
omit `-test-iterations 8`.

For the colon experiment, in an isolated checkout change the single `let window = NSWindow(`
in `PerformanceTests/AppBackedEditorPerformanceTestSupport.swift` to
`let window = CompletionTimingWindow(` and append the
[probe](../evidence/2026-12-20-completion-colons/CompletionColonProbe.swift). Repeat the build
for each revision. Use
`PerformanceTests/AppBackedEditorPerformanceTests/testClosingColonWithVisibleSuggestions` with
`-test-iterations 4`. The test window reports itself as key even in a background host. The
test makes the editor first responder and sends Control-Space through its key-equivalent
handler. Check the visible child window directly. In two preliminary builds a direct
completion call or a check of `isCompletionActive` let the compiler emit different test
instructions on Main. Both builds were rejected before measuring.

For the stage breakdown, start with the unmodified primary checkout, apply the
[test patch](../evidence/2026-12-20-completion-colons/stages.patch) and rebuild. The original
helper yields once and calls `layoutSubtreeIfNeeded()`. The patch timestamps the same two
operations separately and prints their durations after stopping the clock. Repeat the original
hosted test, reversing the order of all 36 hosted launches. Because the instrumentation adds
work between edits, keep this series separate.

The three-build order used two copies of every permutation of `(main, reviewed, fixed)`. The
direct order used 12 copies of both orders of `(main, fixed)`. Shuffle each list with a fresh
Python `random.Random(395)`. For the colon comparison use the six orders in the recorded
launch table. All times in the launch tables use UTC.

## Remaining checks

Before sign-off, measure physical key-to-screen time on Main and the candidate under
comparable conditions, including the first suggestion list after launch, rapid closing
punctuation, a list that has settled, and Zhuyin input while suggestions are visible. Check
the [M4 completion scenarios](../m4-checklist.md#completion-engine) on the desktop. The
automated input-method checks exercise behavior only.
