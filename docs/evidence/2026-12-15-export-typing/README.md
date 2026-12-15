# Return and Backspace during the first PDF export

This directory contains a Release experiment for macOS arm64. The runner changes only a temporary
source archive. Run the checks from the repository root with Python 3.9+, Git and tar. Neither
check takes the Xcode lock. A clone with main's history also needs the two PR commits listed
under [Identical test inputs](#identical-test-inputs). Fetch them if necessary.

```sh
git fetch origin refs/pull/384/head refs/pull/390/head
```

The runner uses the pinned commit IDs even if either branch advances. A shallow checkout needs
the history through `109a5f0d` as well.

```sh
evidence=docs/evidence/2026-12-15-export-typing
python3 -B "$evidence/replay.py" --check
python3 -B "$evidence/selftest.py"
```

`--check` assembles a small subset of the archive, applies the test patch, checks the fixture and
the three resulting SHA-256 digests, then switches all four source combinations in place.
`selftest.py` adapts historical records in memory to exercise the arithmetic and validation.
It synthesizes the missing timestamps and launch metadata. Its output is never experimental data.

## Exclusive run

Use an interactive macOS arm64 session with Xcode, XcodeGen and a two-level CPU supporting the
existing `ThreadCounters` probe. Leave the desktop idle. The runner acquires
`/private/tmp/plainsong-xcodebuild-test.lock` itself. Run it directly. It waits for an active
native run to finish before creating its scratch directory. Use `--no-wait` to exit 75 on contention.

```sh
python3 -B "$evidence/replay.py" --run
```

The default order is `main combined combined main combined main main combined`. All builds
finish before the first timed launch. Each launch runs one named hosted XCTest in a fresh process.
The runner checks for active compiler processes before each launch. It records the one-minute
load and takes all launches by default. `--max-load 12` adds a launch ceiling. Admission waits
at most 120 seconds per launch and stops the series if the machine stays busy.

| Optional argument | Effect |
| --- | --- |
| `--four` | Adds editor-only and export-only builds. Four blocks of four launches balance position and ordered neighbors within blocks. |
| `--full-pdf` | Replaces the short PDF input with the entire fixture. Run separately. The prior experiment saw a full PDF exceed two minutes under load. |
| `--scratch /Volumes/Bench` | Creates a unique run under an existing APFS directory. The default parent is `/private/tmp`. |
| `--packages /path/to/SourcePackages` | Clones an existing pinned, clean Xcode package directory on the same APFS volume. Xcode may fetch missing dependencies during a real build. |

Budget roughly 7–12 minutes for the default pair or 12–22 minutes for four builds on the reference
M1 Pro at comparable load. The previous export-only logs took 142 and 56 seconds to build, then
19–22 seconds per launch. The editor changes rebuild more packages. Allow several GiB of free
space (plan for 3–5 GiB, unmeasured). A full source archive has about 39 MB of file data.
One source directory, DerivedData directory, package checkout and package cache serve the whole
run. Each Release snapshot uses `cp -cR` within that volume. There are four build jobs, no
index store, no npm step and no UI test target. Each build has a 20-minute timeout. Each launch
has a 120-second timeout, increased to 360 seconds for full PDF. The original driver caps each
input schedule at 1,500 keys, about 120 seconds. An overrun fails the experiment.

## Identical test inputs

| Input | Revision | Use |
| --- | --- | --- |
| main | `c8eda469a28c9f457c3e6eb58aaa18e139c6b727` | Immutable base for every build, including the committed preview bundle and package pins |
| #384 | `0a4d2271ab604b136a9e7907aaab41e369f74fdc` | `ReviewTyping.swift` and six production overrides for the editor arms |
| #390 | `c18305822275745100e1ec89667e8c47ea55b8da` | `AppBackedEditorPerformanceTests+ExportInput.swift` and three production overrides for the export arms |

`inputs.py` checks the production paths against each merge base. #384 forked at `109a5f0d`.
Its seventh changed file, `MarkdownTextView+HighlightApply.swift`, already matches main.
The editor arms retain main's newer syntax theme and MarkdownCore changes. The combined arm
is a synthetic overlay of the nine files. Use `--four` to estimate the two individual effects.
The later PDF-first update on #390 (`c3d42bb2`) has identical app and package sources.
The harness uses the earlier test file because the patch sets the PDF-first order itself.

`probe.patch` changes only three files under the scratch `PerformanceTests` directory. The runner
checks their patched hashes and all Swift test sources across builds. It checks the Release
compile log, the editor file list, package revisions, bundled fixture, distinct app hashes,
the manifest and binaries before launch, the actual running host path and one named passing test.
It records whether the test executables match byte for byte. Check `identicalTestExecutables`
before drawing conclusions. An editor interface change can affect the compiled test bundle.

## Workload and timing

1. The #384 control uses the original 800 × 840 editor and only its Return scenario. Thirteen
   Return and Backspace pairs sleep 80 ms after each edit. The first pair is omitted. The
   remaining 12 pairs keep the update, display, main-thread CPU, instruction and cycle counters.
   There are no deadlines in this control. Earlier scenarios and the original standalone linker
   are absent, so compare arms within this run.
2. The #390 control uses a new 800 × 240 editor with 1,048,600 English bytes and caret 284.
   It schedules 32 idle keys. A separate editor and session own the export to avoid invalidating
   the captured snapshot. The **first export is PDF with input**. PDF without input follows,
   then HTML with input and HTML without input. There is no HTML warm-up. System caches may persist.
3. PDF stops before `## Section 00161` in `Fixtures/large-1mb.md` at 132,076 bytes and 160
   omitted images. HTML and optional full PDF use 1,048,962 bytes and 1,274 omissions. The driver
   checks successful writes, output length, omissions, render version, session text, caret,
   edit version and hosted updates. A synthetic Return event alternates with `deleteBackward(nil)`.
4. Deadline `40 + 80 × index` is relative to the operation start in ms. The driver keeps at least
   16 complete pairs. Count every deadline strictly before completion, including a key that starts
   after completion. Keep later keys in the archive. `armed` is the time just before sleeping.
   `armedLate` counts keys already overdue there. `wait` runs from deadline to main-actor resumption.
   `handler` and `update` are cumulative from resumption. `startToDisplay` ends when
   `displayIfNeeded()` returns. `dueToDisplay` includes the wait. All timings are in ms.
5. `admitted` marks the return from starting the export task. `inspected` marks destination
   inspection. `dispatch` and `renderComplete` come from `PreviewRenderTiming` and use system
   uptime sampled next to the continuous clock. Treat cross-clock comparisons as approximate.
   `prepared` precedes the final write. `preSend` and `postSend` classify deadlines. The last
   table also classifies the display endpoint. The archive includes run-loop intervals of at
   least 2 ms starting before finish. Peak wall and CPU are separate maxima. Use total main CPU
   only for exports without typing, since the input schedule can outlast the write.

## Review the evidence

The printed evidence directory retains raw logs, admission readings and `manifest.json` with
commits, commands, source and binary hashes, available bytes and tool versions. The runner removes
its private builds and Xcode result bundles on normal exit or a handled failure. A failed or
skipped launch stops the series. Keep the logs and report incomplete coverage separately.
Each `EXPORT_INPUT` or `REVIEW384` record ends with ` END_SAMPLE`. This keeps
unrelated process diagnostics outside the parsed values even when they share
a line. The verifier rejects missing terminators and joined records. It resolves
the logged absolute app path and the expected one before comparing them.

```sh
run=/private/tmp/export-typing-REPLACE_WITH_PRINTED_SUFFIX
python3 -B "$evidence/analyze.py" "$run" | cmp - "$run/summary.tsv"
python3 -B "$evidence/analyze.py" "$run/samples.txt.gz"
```

The directory command checks the log hashes and reconstructs the uncompressed archive before
reporting. The gzip command works without the logs. `summary.tsv` has five tables covering each
export, aggregate dispatch and finish times, pooled events, per-launch Backspace tails, and the
first scheduled pair plus all events reaching 16 ms. Medians use the middle two values for
even samples and p95 uses nearest rank. The worst Backspace uses deadline through display for
scheduled runs and start through display for paced runs. Events from one process are correlated.

The [December 15 report](../../perf/2026-12-15-export-typing.md) links the completed four-build
run, its inputs, results and limitations. Recompute the committed summary without Xcode using
the command below. These diagnostics leave the [physical typing gate](../../release-performance.md)
and hardware IME checks open.

```sh
python3 -B "$evidence/analyze.py" "$evidence/samples.txt.gz" | cmp - "$evidence/summary.tsv"
```
