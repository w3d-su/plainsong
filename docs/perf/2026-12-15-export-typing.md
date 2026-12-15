# Return and Backspace during PDF-first and HTML export

The December 15, 2026 experiment asks how the editor changes in
[#384](https://github.com/w3d-su/plainsong/pull/384) interact with the export
changes in [#390](https://github.com/w3d-su/plainsong/pull/390). The earlier
PDF-first comparison saw a worse maximum and Backspace p95 despite lower
overall PDF p95. This run separates time waiting for the main actor from time
spent handling an edit and updating the window.

**The first PDF pair is still slow.** In every process, both the first Return
and the first Backspace took at least 16 ms from deadline through display.
On the combined build, all nine slow PDF inputs finished before render
dispatch. HTML p95 fell from 37.701 ms on main to 10.466 ms with both
changes. The combined build still had three slow HTML inputs.

## Inputs

All builds start with main `c8eda469`. The editor arm overlays six production
files from `0a4d2271`. The export arm overlays three from `c1830582`. The
combined arm uses both sets. The later `c3d42bb2` revision of #390 has identical
application and package sources. Its test driver differs. The shared probe
sets the order and captures timestamps in a temporary source archive.

The machine was an eight-core M1 Pro with 16 GiB running macOS 27.0 (26A428),
Xcode 27.0 (27A5194q) and XcodeGen 2.46.0. The four Release builds use arm64,
the same package revisions, 38 identical Swift test sources and
`Fixtures/large-1mb.md`. The [runner and workload](../evidence/2026-12-15-export-typing/README.md)
describe the pinned sources, compiler checks, launch order and validation.

Each process starts with 12 measured Return and Backspace pairs paced by an
80 ms sleep after each edit. A new editor then schedules 32 idle inputs at
80 ms intervals, starting at 40 ms. A second document exports a 132,076-byte
PDF input with 160 omitted images, then a 1,048,962-byte HTML input with 1,274
omissions. Each product runs with input first and alone second. The first PDF
shares no preceding HTML export in the process. The solo measurements can
benefit from warmed caches.

Keep inputs whose **deadline** precedes the end of the export, even if
execution resumes later. The scheduled interval runs from the deadline to
the return of `displayIfNeeded()`. The paced control starts at the handler
and has no deadline. All timings are milliseconds. The tables use the median
and nearest-rank p95. Keys within one process share the same environment.

## Results

All 16 named tests passed the workload assertions. Each build ran once in
each position across four blocks. The test executable had SHA-256
`591b2dfcc9b7b3b95bcfd3744cc73d42d604c7b8425ab352f537f612a92259dd`
in four distinct apps. One-minute load ranged from 7.02 to 25.33 before
launch and from 7.02 to 23.78 at test entry. The 1,920 key records include
295 deadlines after completion, excluded from the two export tables. The
archive also contains 64 completed exports and 1,510 run-loop intervals.

### Scheduled input during export

Wait ends when the main actor resumes. Edit p95 runs from resumption through
display. Total includes the wait. The p95 values can come from different
events. The Backspace column uses only that subset of the total interval.

| Export | Build | Keys | Wait p95 | Edit p95 | Total median | Total p95 | Total max | Total ≥16 | Backspace p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| PDF | Main | 90 | 136.426 | 9.386 | 6.747 | 178.295 | 290.045 | 13 | 104.323 |
| PDF | Editor | 81 | 79.777 | 7.534 | 5.818 | 96.339 | 171.330 | 11 | 80.312 |
| PDF | Export | 86 | 78.726 | 11.480 | 6.328 | 129.982 | 239.321 | 15 | 64.805 |
| PDF | Combined | 77 | 78.650 | 53.848 | 5.688 | 133.289 | 208.681 | 9 | 68.924 |
| HTML | Main | 101 | 19.313 | 13.818 | 6.509 | 37.701 | 91.329 | 9 | 49.229 |
| HTML | Editor | 101 | 22.480 | 9.483 | 5.625 | 39.995 | 71.928 | 11 | 11.562 |
| HTML | Export | 97 | 10.998 | 15.418 | 6.403 | 22.603 | 83.395 | 6 | 8.074 |
| HTML | Combined | 96 | 5.524 | 6.739 | 5.440 | 10.466 | 44.582 | 3 | 7.233 |

Launch 8 shows why a slow Backspace needs a timeline. The first Return was
due at 40 ms, resumed at 169.907 ms and finished display at 248.681 ms.
That is 129.907 ms of waiting plus 78.774 ms through display, including
11.663 ms of main-thread CPU. The following Backspace was already overdue
when the driver scheduled it. It took 133.289 ms from its deadline but
only 3.274 ms after resumption. The render was sent at 393.216 ms. The
driver issues keys serially, so its backlog contributes to the measured wait.

For PDF on the combined build, five of the nine late inputs were already
overdue when armed. All 60 deadlines after dispatch finished within 16 ms,
with a maximum of 14.491 ms. The other builds had zero, two and four late
post-dispatch inputs on main, editor and export respectively. Each build
had four PDF edits taking at least 16 ms after resumption. At 77 keys these
four enter the combined p95, while at 90 keys they fall outside main's p95.
The combined PDF edit p95 warrants attention even though total p95 fell.

### Controls and export cost

The paced control measures 96 keys per build, and idle measures 128. Solo CPU
is the median main-thread CPU during an export without scheduled typing.
Dispatch and finish are median elapsed times for exports with typing.

| Build | Paced median | Paced p95 | Paced ≥16 | Idle median | Idle p95 | Idle ≥16 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Main | 16.443 | 28.328 | 49 | 14.526 | 20.513 | 39 |
| Editor | 14.490 | 25.814 | 42 | 13.251 | 18.888 | 29 |
| Export | 14.924 | 28.376 | 43 | 14.487 | 21.154 | 33 |
| Combined | 13.262 | 27.134 | 31 | 12.874 | 19.652 | 27 |

| Build | PDF solo CPU | PDF dispatch | PDF finish | HTML solo CPU | HTML dispatch | HTML finish |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Main | 99.868 | 490.018 | 1788.958 | 218.539 | 177.156 | 1946.674 |
| Editor | 95.025 | 349.637 | 1595.246 | 214.304 | 178.548 | 2031.015 |
| Export | 75.298 | 320.953 | 1579.386 | 143.685 | 179.106 | 1958.097 |
| Combined | 82.784 | 304.275 | 1543.964 | 135.904 | 166.373 | 1933.810 |

The export changes reduced measured solo CPU with either editor. The
editor-only build had the lowest PDF total p95. The idle control also varies
across builds, and four launches per build cannot establish a stable effect
on the tail. The next useful trace covers the first PDF input before
dispatch, particularly destination inspection and the hosted update.
The [existing first-keystroke decision](../decisions/2026-11-28-export-e9-typing-owner-acceptance.md)
is unchanged. The short PDF input leaves full-size PDF behavior open.

## Reproduction

Runner `2f4beb5a` produced the [manifest](../evidence/2026-12-15-export-typing/manifest.json),
[raw records](../evidence/2026-12-15-export-typing/samples.txt.gz) and
[summary tables](../evidence/2026-12-15-export-typing/summary.tsv). Rebuilding
the archive from the 16 logs reproduced the uncompressed bytes. Both paths
reproduced the summary byte for byte. The seven verifier tests passed.

```sh
evidence=docs/evidence/2026-12-15-export-typing
python3 -B "$evidence/analyze.py" "$evidence/samples.txt.gz" | cmp - "$evidence/summary.tsv"
python3 -B "$evidence/replay.py" --check
python3 -B "$evidence/selftest.py"
python3 -B "$evidence/replay.py" --run --four --packages "$packages" --scratch "$scratch"
```

Set `packages` to clean pinned Xcode SourcePackages and `scratch` to an
existing directory on the same APFS volume. The runner acquires the shared
Xcode lock and checks for compiler processes before each launch. The run used
no load ceiling. The physical keyboard, IME and display checks in the
[release plan](../release-performance.md) remain open.

An initial run stopped after one successful main launch. Foundation logged
the app under `/tmp` and the manifest used `/private/tmp`. The verifier
now resolves both absolute paths. Rechecking that log accepted the main
host and rejected all three other hosts. A second attempt stopped at launch
five when a WebKit diagnostic followed the final number on the same line.
Every record now includes an explicit terminator. The comparison starts
again at launch one and excludes both incomplete attempts.
