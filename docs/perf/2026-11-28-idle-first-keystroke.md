# The first keystroke after an idle pause of 2 s or more

- Date: 2026-11-28; reruns on 2026-11-30 and 2026-12-01 (runs I and J)
- Commit: `main` at `15ec386f`, plus this PR's probe changes (test code only). The
  editor's product code is unchanged.
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro
  (MacBookPro18,3; 6 performance and 2 efficiency cores, 16 GB), screen unlocked,
  testable Release (`-O`, `ENABLE_TESTABILITY=YES`). The one-minute load of each run is
  in the run list below. The hosted test app is never the active app
  (`NSApp.isActive == false`); its main thread runs at user-interactive QoS (33).
- Fixture: `Fixtures/large-1mb.md` (1,048,962 bytes, ASCII). Budget: `agent.md` §12,
  typing < 16 ms.
- Procedure: `AppBackedEditorPerformanceTests/testFirstKeystrokeAfterAnIdlePause` with
  `TEST_RUNNER_PLAINSONG_RUN_IDLE_KEYSTROKE_PROBE=1`, built with `xcodebuild -scheme
  PerformanceTests -configuration Release ENABLE_TESTABILITY=YES build-for-testing` and
  run with `test-without-building`. Options are listed under "The probe".
- Result: In hosted run G, low-fault keystrokes retired about 48 M main-thread
  instructions. Their median handler time was 5.15 ms on performance cores and
  15.97 ms on efficiency cores. In loaded run A, 70.4–94.4% of the follow-up
  keystrokes in each idle group spent a majority of their cycles on efficiency cores.
- With nothing but counter reads before the first keystroke (November 30 rerun), the
  first-keystroke median was 17.9–24.7 ms after 5–20 s, against 13.8–15.0 ms for
  the follow-ups, mostly on efficiency cores under load 14.5–31.6.
- Under memory pressure the first keystroke decompresses heap pages. In run J
  (December 1, no census, the corrected `keepWarm` walk), 5 of 24 first keystrokes
  without `keepWarm` decompressed at least 4 MiB: median 1,023 faults, 6.2 ms system
  time and 8.2 M extra instructions. None of the 12 `keepWarm` first keystrokes
  decompressed 1 MiB. First keystrokes that decompressed less than 1 MiB were still a
  median 2.6 ms slower than their follow-ups, 27 of those 29 on efficiency cores, so
  decompression is only part of the after-idle cost. An earlier December 1 run under
  heavier load (J0) agreed: 8 of 24 decompressed at least 4 MiB, no `keepWarm` one
  decompressed 1 MiB, and the gap without decompression was 3.6 ms.
- Heap attribution right after the first keystroke (runs I and I0) found mostly small
  Core Foundation, AppKit and SwiftUI blocks and unnamed buffers, and in four of twelve
  trials about 1 MiB of Swift string storage, the size of the document's native source. No
  single structure explains the cost. The E9 overruns remain open under §12: the E9
  runs recorded neither per-core cycles nor compressed memory.

## The probe

The probe from `docs/perf/2026-11-18-keystroke-native-copy.md` now waits 0.1, 1, 2, 5,
10 and 20 s (`…_IDLES_MS`), then types `…_KEYSTROKES` (default 10) keystrokes 80 ms
apart. For each keystroke it records:

- the hosted §12 measure ("handler") and the main thread's CPU time;
- from `thread_selfcounts` kind 4 (`THSC_TIME_CPI_PER_PERF_LEVEL`), the main thread's
  instructions, cycles, user time and system time on each core type. The field order
  was checked with a compute loop and a syscall loop; counts include kernel mode;
- the process's page faults (`TASK_EVENTS_INFO`) around the handler and insertion.

`IdleKeystrokeOptions` validates the options: an unknown `PLAINSONG_IDLE_KEYSTROKE_*`
variable, an arm or idle it cannot parse, a duplicate entry, a flag other than `0` or
`1`, an out-of-range count or idle (idles up to an hour) fails the run, and so does a
misspelt prefix (`PLAINSONG_IDLE…`). A refused per-level counter read fails it too.
Before December 1 the probe dropped what it could not parse, so `…_ARMS=bogus` ran no
trial and passed.

Opt-in diagnostics:

- `…_MEMORY=1` adds process memory snapshots before and after the idle and around each
  keystroke. `memoryAfterIdle` is sampled before the touch arm and `memoryBefore` after
  it. Both are a single `task_info` call (4 µs in a standalone process); the malloc
  totals, whose `malloc_zone_statistics` locks and reads every zone (0.24 ms there),
  are only read before the idle and after a keystroke. `memoryBefore.compressed -
  memoryAfter.compressed` is what a keystroke decompressed. The change of
  `compressed` over the idle also counts pages compressed earlier and freed during it.
- `…_REGIONS=1` walks VM regions around the first keystroke to count compressed and
  resident pages by tag. A standalone Release measurement of the census took 35–38 ms
  on this Mac. Use the default `none` arm with diagnostic flags unset for latency and
  core placement. Region, heap and active-arm runs also collect memory snapshots, and
  region and heap runs print that their first-keystroke timing is not the editor's.
- `…_ARMS` interleaves the arms below with the idles in a seeded order. `none` only
  waits. The touch arms read one part of the keystroke's memory after the idle, before
  the first keystroke: `storage` (every UTF-16 unit of the text storage), `attributes`
  (every attribute run), `native` (every byte of the published source), `malloc`
  (allocations the size of the native copy's scratch and result) and `copy` (one native
  copy). `keepWarm` walks the heap regions during the idle, 500 ms after the previous
  walk ended, and ends the last walk at least 500 ms before the first keystroke (an idle
  under 1.5 s has no walk). It reads one byte (a checked `mach_vm_read_overwrite`) of
  each page `mincore` reports both resident and anonymous
  (`MINCORE_INCORE | MINCORE_ANONYMOUS`), in regions whose share mode is private or
  copy-on-write.
  `regionWalk` makes the same walk and queries without the reads. The sample's `walk`
  counts the anonymous pages, the other resident pages (file-backed or shared, never
  read) and failed queries or reads, and records the walks' time and the gap from the
  last walk to the end of the idle, a lower bound on the gap to the keystroke.
- `…_HEAP=1` records which pages of the nano, tiny, small, medium and generic malloc
  regions were compressed before the first keystroke (`mincore`) and, right after the
  keystroke's counters and before the malloc totals are read, which of them it
  decompressed. A heap trial types that one keystroke (`…_KEYSTROKES` must be 1) and
  then walks the malloc zones' in-use blocks, copying each matching block's range and
  first word while its zone is locked. Class lookup uses those snapshots after the walk.

Before December 1 the `keepWarm` walk read every page `mincore` reported resident.
`MINCORE_INCORE` means resident in the machine, not mapped by this process, so the
walk also mapped clean file-backed and shared-cache pages that other processes kept
resident. In one 1 s `keepWarm` trial of that probe the test process's resident size
rose from 139.8 to 235.4 MiB with no compression. A standalone copy of both walks, in
a process with a 200,000-block heap and AppKit and SwiftUI loaded, read 30,922 pages
with the old walk and raised the resident size by 42.5 MiB with an unchanged footprint.
The corrected walk read 3,137 anonymous pages, skipped 27,798 others and raised it by
0.1 MiB. In the probe (1.2 s, two trials) the corrected walk read 2,706 anonymous pages
per walk, skipped 43,402 and left the resident size unchanged over the idle. A walk
takes about 200 ms in the standalone process and 240–260 ms in the probe, most of it
`mincore`.

## Runs

| Run | Time | Load (1 min) | Content |
|---|---|---|---|
| A, loaded sweep | 14:03–14:07 | 7.4–25.2 | 6 idles × 6 repetitions × 10 keystrokes |
| B, memory | 14:09–14:12 | 12.4–18.4 | 5 idles × 4 × 5 |
| C, touch arms | 14:14–14:19 | 5.7–21.0 | 12 s × 6 arms × 4 × 3 |
| D, region census | 14:21–14:25 | 4.5–7.9 | 12 and 20 s × 5 × 2 |
| E, heap blocks | 14:27–14:30 | 5.1–10.2 | 12 and 20 s × 5 × 2 |
| F, keep-warm | 14:33–14:40 | 5.1–10.7 | 2, 10 and 20 s × 3 arms × 4 × 5 |
| G, light sweep | 14:40–14:45 | 3.7–6.9 (22.1 at the end) | as A |
| H, keep-warm | 14:46–14:56 | 7.9–23.4 | 10 and 20 s × 3 arms × 6 × 5 |
| I0, heap blocks, one keystroke | Dec 1, 19:53–19:55 | 24.3–46.4 | 20 s × 6 × 1 |
| J0, keep-warm, corrected walk | Dec 1, 19:55–20:04 | 27.8, 7.9–19.6, then 163.3–171.2 | 10 and 20 s × 3 arms × 6 × 5 |
| I, as I0, final probe | Dec 1, 20:20–20:22 | 6.4–10.7 | as I0 |
| J, as J0, final probe | Dec 1, 20:22–20:31 | 5.5–20.6 | as J0 |

From 13:50 to 14:20 another session ran a Debug build of Plainsong and then 20 or more
HTML and PDF exports on this Mac. Runs A–C fall in that window. Load and memory
pressure could affect both latency and fault counts. The probe gained instrumentation
between runs. A recorded thread and process fault counters, B added memory snapshots,
C added touch arms, and D–H collected VM region snapshots. In D–H, only the first
keystroke followed a main-thread VM census. This can affect core placement and
comparisons of the first keystroke with later ones. F and H also used the earlier
`keepWarm` walk (see "The probe"), and E attributed blocks after the whole burst; I
and J repeat those two experiments with the corrected probe and no census. I0 and J0
ran a version with two faults that I and J fix: in J0 a walk could end right before the
first keystroke, and in I0 the malloc totals were read before the decompressed pages
were listed. In J0, another session's iOS simulator tests resumed during repetitions
5 and 6.

## November 30 timing rerun

The revised default probe ran the same 360-keystroke sweep with all diagnostic flags
unset, in the inactive testable Release host on the same M1 Pro. The one-minute load
at launch and after each repetition ranged from 14.5 to 31.6. A repository formatting
check overlapped part of the sweep. All 360 JSON samples omitted the memory and VM
region snapshots. Each row gives the handler median and the number of keystrokes
with a majority of cycles on E cores.

| Idle | First ms | Follow-up ms | First on E | Follow-ups on E |
|---|---:|---:|---:|---:|
| 0.1 s | 13.58 | 14.59 | 5/6 | 42/54 |
| 1 s | 14.21 | 14.53 | 6/6 | 49/54 |
| 2 s | 14.56 | 13.97 | 4/6 | 52/54 |
| 5 s | 17.94 | 13.78 | 5/6 | 45/54 |
| 10 s | 23.14 | 14.97 | 6/6 | 44/54 |
| 20 s | 24.72 | 14.71 | 5/6 | 44/54 |

With the census disabled, first-keystroke medians exceeded 16 ms at 5, 10 and 20 s
in this run. The different host loads prevent using the difference from run G as
an estimate of the census's effect.

## By idle time, loaded and light

Medians of six trials for the first keystroke, and of 54 for keystrokes 1–9. "On E" is
the share of keystrokes with more than half of their cycles on efficiency cores.
Instructions are main-thread instructions, including kernel mode.

| Idle | Run | Handler ms, first / 1–9 | Instructions M, first / 1–9 | System ms, first | Faults, first | On E, first / 1–9 |
|---|---|---|---|---|---|---|
| 0.1 s | A | 15.42 / 14.79 | 48.65 / 48.70 | 0.92 | 5 | 4 of 6 / 77.8% |
| 1 s | A | 13.51 / 15.76 | 48.43 / 47.92 | 0.75 | 10 | 4 of 6 / 81.5% |
| 2 s | A | 20.36 / 14.27 | 49.22 / 47.91 | 1.56 | 24 | 6 of 6 / 70.4% |
| 5 s | A | 22.57 / 14.78 | 54.86 / 48.28 | 4.18 | 700 | 5 of 6 / 77.8% |
| 10 s | A | 25.99 / 14.83 | 59.56 / 47.79 | 6.10 | 1,311 | 5 of 6 / 94.4% |
| 20 s | A | 22.65 / 15.11 | 59.86 / 47.73 | 7.42 | 1,290 | 3 of 6 / 83.3% |
| 0.1 s | G | 5.29 / 12.72 | 48.44 / 48.37 | 0.12 | 11 | 0 of 6 / 68.5% |
| 1 s | G | 5.44 / 11.77 | 48.28 / 48.45 | 0.22 | 13 | 0 of 6 / 68.5% |
| 2 s | G | 5.49 / 12.85 | 48.03 / 47.88 | 0.28 | 50 | 0 of 6 / 61.1% |
| 5 s | G | 6.13 / 10.75 | 49.29 / 47.56 | 0.37 | 88 | 0 of 6 / 50.0% |
| 10 s | G | 5.51 / 12.24 | 47.38 / 47.94 | 0.36 | 140 | 0 of 6 / 63.0% |
| 20 s | G | 7.60 / 13.68 | 53.84 / 48.24 | 2.84 | 1,159 | 0 of 6 / 66.7% |

Run A has timing similar to the no-export E9 bursts documented in PR #315.
After 2–20 s the first keystroke takes 20–26 ms against 14–15 ms. In run G, at lower
load, the first keystroke after every idle ran on a performance core, and the burst
behind it spent a majority of cycles on efficiency cores in 50–69% of samples.
The first-keystroke median was lower at every idle. At 2 s, one performance-majority
first keystroke took 15.37 ms and 1,446 faults as compressed memory fell by 14.8 MiB.

### Core type sets most of the time

Keystrokes with fewer than 100 faults, by where their cycles ran:

| Run | Core | n | Instructions M | Cycles M | CPU ms | Handler ms |
|---|---|---|---|---|---|---|
| G | performance (> 90% of cycles) | 124 | 48.15 | 15.65 | 5.15 | 5.15 |
| G | efficiency (> 90%) | 140 | 48.07 | 26.39 | 15.73 | 15.97 |
| A | performance | 20 | 47.90 | 18.72 | 6.27 | 6.67 |
| A | efficiency | 129 | 48.13 | 30.09 | 15.46 | 17.13 |

On an efficiency core the same work takes 1.7 times the cycles at about half the clock,
three times the time in run G. The measurements cover an inactive host at
user-interactive QoS. Placement in a frontmost editor and in the E9 runs is unknown.

### Compression adds kernel work

First keystrokes with at least 900 process faults, by idle:

| Run | 0.1 s | 1 s | 2 s | 5 s | 10 s | 20 s |
|---|---|---|---|---|---|---|
| A | 0 of 6 | 0 of 6 | 0 of 6 | 3 of 6 | 4 of 6 | 6 of 6 |
| G | 0 of 6 | 0 of 6 | 1 of 6 | 1 of 6 | 1 of 6 | 5 of 6 |

Each such keystroke took 911–1,602 faults and 2.6–15.2 ms of main-thread system time.
By the medians it retired 5.6–12 M more instructions. The counters combine user
and kernel instructions. Run A recorded no compressed-memory snapshot.

Run B followed the memory. In the seven idles that compressed (all at 10 and 20 s), the
process's compressed memory grew by 14.5–33.0 MiB and its anonymous memory fell by
17.7–41.3 MiB. The first keystroke then decompressed 9.5–15.9 MiB and took 903–1,399
process faults, 469–749 recorded by the end of `insertText`. The remaining faults
occurred before the hosted update settled. Its resident size grew by 11.6–17.7 MiB. The
keystroke after it decompressed at most about 1 MiB. Malloc's totals barely changed and
its reusable memory stayed at zero: the pages were compressed, not freed.

## Which memory

**Document buffers.** Run C touched one candidate area after a 12 s idle. In eight
trials, compressed memory was at least 12 MiB above its pre-idle level **after**
the touch. Those touches took 2–149 faults and the next keystroke took 997–1,298.
A touch that decompressed enough pages could move its trial below the threshold.
These eight trials therefore give no upper bound on faults attributable to document
buffers. Run C has no pre-touch snapshot from which to reconstruct that cohort.

On November 30 the six touch arms ran twice at 12 s with the new pre-touch snapshot.
Nine of 12 trials had gained at least 12 MiB **before** the touch. Both `copy`
trials qualified (27.16 and 18.34 MiB). The copies took 228 and 236 process faults,
and their first keystrokes still took 1,151 and 973. Across all nine qualifying trials,
the first keystroke took 904–1,417 faults. Neither `native` trial met the threshold.
Those snapshots still read the malloc totals right before the touch and the keystroke.

**Small heap pages.** Run D counted the 16 KiB pages that the first keystroke
decompressed, by VM region tag, over ten trials (31–903 pages per trial, 4,604 in all):

| Region tag | Pages | Share |
|---|---|---|
| `MALLOC_SMALL` | 3,866 | 84.0% |
| untagged | 497 | 10.8% |
| unnested shared-region data (tag 35) | 161 | 3.5% |
| Core Animation, malloc, stack, malloc tiny, other | 80 | 1.7% |

None came from the large or medium malloc regions that hold the document's
megabyte-sized buffers in that run.

Runs I0 and I named the blocks on the decompressed malloc pages right after the first
keystroke (one keystroke per trial, first words copied under the zone lock). I0's six
trials decompressed 3, 91, 102, 122, 570 and 666 malloc pages, I's 1, 2, 7, 67, 182 and
184. In I0's two largest (6.8 and 7.8 MiB of blocks):

| Blocks on those pages | KiB | Blocks |
|---|---|---|
| non-object, 1–16 KiB | 3,994–4,156 | 537–603 |
| non-object, ≤ 1 KiB | 1,869–2,444 | 19,284–27,017 |
| `__NSCFType` | 163–195 | 2,831–3,128 |
| non-object, 16–128 KiB | 120 | 5 |
| `__NSCFString` | 101–113 | 1,644–1,912 |
| `_NSViewLayoutAux` | 76–79 | 175–182 |
| `__NSCFSet` | 33–43 | 725–930 |
| `Swift.__StringStorage` | 39–41 | 113–119 |
| `NSKeyValueDependency` | 17–38 | 563–1,244 |
| `SwiftUI.PropertyList.Element` | 20–23 | 134–150 |

I0 read the malloc totals before listing the decompressed pages. That can only add
allocator bookkeeping pages, which hold no live block, so the attributed blocks stand.
Run E (before December 1) had found the same mix, but it walked the heap after the
whole burst and read class words after releasing the allocator lock, so its table is
withdrawn.

In I's trials with 67, 182 and 184 pages, 1,024–1,040 KiB of the attributed blocks were
Swift string storage (one block, then twelve), and the rest of the two larger trials was
mostly 1–16 KiB non-object buffers (1,334 KiB). In I0's trial with 91 pages, 1,008 of
the 1,346 KiB attributed lay in one Swift string storage of about 1 MiB. That is the
size of the document's native source. Since only those malloc regions are listed, these
strings were in medium or generic malloc regions; the attribution does not record a
block's region tag, so the data cannot tell which. Run D saw no decompression in medium
regions and a little under the generic tag, so where it happens varies from run to run.
Large allocations (`MALLOC_LARGE`, its reused variant, `MALLOC_HUGE`) each have a region
of their own, which the census counts by tag and the attribution does not list, so a
decompression there would go unattributed. Run D found none there. Since the walk
follows the keystroke, it cannot tell whether the keystroke read an old document string
there or wrote its new native copy into freed pages that had been compressed. Run D's
census counts process-wide page transitions; the attribution lists the live blocks
overlapping the decompressed malloc pages when the keystroke ended, including blocks it
allocated. Neither identifies which block or thread triggered a fault, and a page
decompressed by a read of malloc's own free-list links has no live block to name.

**Keeping pages resident.** Run J interleaved `none`, `keepWarm` and `regionWalk` at
10 and 20 s with the corrected walk and no census. The last walk ended a median 0.8–1.2 s
(at least 0.55 s) before the end of the idle, so at least that long before the first
keystroke. Medians of six first keystrokes and 24
follow-ups; "≥ 4 MiB" counts first keystrokes that decompressed at least 4 MiB:

| Idle | Arm | Handler ms, first / 1–4 | Faults, first (max) | System ms, first | Instructions M, first / 1–4 | ≥ 4 MiB | First on E |
|---|---|---|---|---|---|---|---|
| 10 s | `none` | 18.97 / 14.33 | 69 (1,090) | 1.35 | 48.73 / 47.28 | 1 of 6 | 5 of 6 |
| 10 s | `regionWalk` | 17.65 / 14.50 | 9 (1,246) | 0.88 | 47.94 / 48.07 | 1 of 6 | 5 of 6 |
| 10 s | `keepWarm` | 17.94 / 14.50 | 9 (76) | 1.18 | 48.55 / 47.58 | 0 of 6 | 6 of 6 |
| 20 s | `none` | 18.38 / 14.62 | 8 (930) | 0.92 | 48.60 / 48.07 | 1 of 6 | 6 of 6 |
| 20 s | `regionWalk` | 18.57 / 14.53 | 164 (1,023) | 2.95 | 48.78 / 47.37 | 2 of 6 | 5 of 6 |
| 20 s | `keepWarm` | 15.06 / 15.05 | 10 (128) | 0.96 | 47.78 / 47.48 | 0 of 6 | 5 of 6 |

Every `keepWarm` first keystroke decompressed at most 0.5 MiB and took at most 128
faults; the walk read about 1,730 anonymous pages (27 MiB) each time and the resident
size did not grow over the idle. Without the reads, `regionWalk` first keystrokes
decompressed 3.8–13.8 MiB in four of twelve trials, and `none` 1.4–11.2 MiB in three. By
what the first keystroke decompressed, over all arms:

| First keystroke decompressed | n | Handler gap ms | Faults | System ms | Extra instructions M | First on E |
|---|---|---|---|---|---|---|
| ≥ 4 MiB | 5 | 5.26 | 1,023 | 6.22 | 8.22 | 3 of 5 |
| < 1 MiB | 29 | 2.62 | 9 | 0.95 | 0.24 | 27 of 29 |

Medians; the gap is the first keystroke's handler time minus the median of its four
follow-ups, and extra instructions the same difference in instructions. Decompression
adds faults, kernel time and instructions. Without it the first keystroke retires
ordinary instructions yet stays slower. Among those 29, the median gap was 2.1 ms with
`keepWarm`, 2.9 ms with `regionWalk` and 4.5 ms with `none`.

Run J0 (more memory pressure, and a walk that could end right before the keystroke) gave
the same picture: no `keepWarm` first keystroke decompressed 1 MiB, while 8 of the other
arms' 24 decompressed at least 4 MiB. Those 8 took a median 1,142 faults, 7.4 ms system
time and 11.4 M extra instructions, with a gap of 7.9 ms, against 3.6 ms for the 24
first keystrokes of all arms that decompressed less than 1 MiB. Under the load of its
repetitions 5 and 6, two `none` first keystrokes with about 400 faults that decompressed
0.6 and 1.2 MiB took 15.2 and 17.5 ms of system time and 40 and 48 ms in all, so fault
cost also rises with system memory pressure.

Runs F and H had made this comparison with the earlier walk and a census before every
first keystroke. Their tables are withdrawn: the walk changed the process's resident
memory far beyond its own heap, and the census preceded only the first keystroke.

## What Plainsong controls

- **Not the core.** The main thread already runs at user-interactive QoS.
- **Not the compressor.** Keeping about 27 MiB of heap referenced would mean waking the
  main thread twice a second while the user is idle. It would hold memory back from the
  compressor and move the pressure to other apps, against the platform's memory
  management, to save a few milliseconds once per pause, and it leaves the part of the
  cost that comes without decompression. This PR does not do it.
- **The size of a keystroke.** About 48 M instructions on the main thread, of which
  the native source copy is about 24 M in this document
  (`docs/perf/2026-11-18-keystroke-native-copy.md`). Removing the copy could shorten
  every keystroke. Its effect on the first-to-follow-up gap remains unmeasured.

In run J, first keystrokes that decompressed at least 4 MiB cost a median 5.3 ms more
than their follow-ups, and those that decompressed less than 1 MiB 2.6 ms (J0: 7.9 and
3.6 ms). The 17–28 ms E9
observations remain open under §12. Attributing individual E9 overruns requires core
and memory counters around those same bursts.

## Measuring typing on this Mac

Hosted typing times vary by a factor of three with core placement alone. Compare
instructions, and cycles per core type, before handler times. When handler times are
the budget, record the efficiency-core share. A first keystroke after an idle of 5 s or
more also depends on memory pressure from other processes. Runs with `…_REGIONS=1` or
`…_HEAP=1` are diagnostic runs: their first keystroke follows a VM region walk, so its
timing and core placement are not the editor's.

The raw run logs are not committed. Every number above comes from the probe's
`IDLE KEYSTROKE` summary and JSON lines and its `IDLE KEYSTROKE HEAP` lines, except
the standalone measurements in "The probe", which ran the probe's counter, census and
walk code in a separate `swiftc -O` executable.
