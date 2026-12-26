# Fence language completion after combining #344 and #387

On December 15, 2026, the baseline was #387 at `395d040b2be2bc9545d9873c398c688cabc8bf91`.
The first candidate combined #344 at `ddfe639f30a2cafd02cc893a9cfe808e7ac8f495`
with that baseline on `phase3-completion-integration`. Commit `6c61eb4f`
contains the measured code and the initial evidence.
The 19 changed production files in the three measured packages have manifest
SHA-256 `3fb1c782e3aafe6abd3295d17ee8a0ec656cb35d4528b7fdbdf8c5631877eeed`.

```sh
git diff --name-only 395d040b 6c61eb4f -- Packages/MarkdownCore/Sources Packages/EditorKit/Sources \
  Packages/WorkspaceKit/Sources | LC_ALL=C sort | while read -r sourceFile; do
    git show "6c61eb4f:$sourceFile" | shasum -a 256 | sed "s|  -$|  $sourceFile|"
  done | shasum -a 256
```

The machine was an Apple M1 Pro with 16 GB of memory on macOS 27.0 (26A428),
Apple Swift 6.4 (swiftlang-6.4.0.20.104), arm64. Other work ran on the machine
throughout the comparison. SwiftPM builds in this lane ran sequentially with
`--jobs 1 --disable-index-store` and dedicated scratch directories.

## Integration checks

The first language row keeps the typed identifier when alternatives exist.
Accepting it consumes the request, leaves the source and recent items alone and
preserves the new fence for the next Enter. Selecting `swift` instead of `sw`
replaces only the query and still closes the new fence above an existing block.
The EditorKit tests exercise both paths, request supersession, marked text,
same-length edits, view changes, writer authorization and binding revocation.
The MarkdownCore integration case covers a CRLF document, a non-BMP character
before the replacement, a recent language, fenced examples, a following MDX
import and duplicate Greek heading anchors.

All 149 [focused SwiftPM tests](../evidence/2026-12-15-completion-integration/tests.tsv)
passed on the combined code. MarkdownCore ran 100 in Debug, EditorKit ran 32
in Debug and WorkspaceKit ran 17 in Release. Those 17 also passed on #387.
The suite durations in the TSV exclude build time.

On each arm, `CheckInputs` exercised 80,000 cursor queries on 10,000 generated
documents. Its checks cover import agreement, unique heading anchors, the
50-row limit and replacement ranges. Of 7,800 `Parity` results, 7,500 matched
byte for byte. The other 300 added exactly one `sw` row before `swift`, with
the same UTF-16 range. Removing just these rows restored the entire baseline
byte stream, including embedded newlines in snippets.

| Parity output | Bytes | SHA-256 |
| --- | ---: | --- |
| #387 | 5,603,143 | `5450c41d47bd089334c2d2c03a2c71c9c4ff21ab9717e8ea1a17fc0a23bbdf27` |
| Combined | 5,613,043 | `ec6cc8175802620342a0c7081f76738e612aeb449a136f71d11faefbb8b8a831` |

`make format` completed with SwiftFormat 0.64.7 and SwiftLint 0.65.1.
The unrelated SwiftLint corrections to the sidebar, two iOS composition files
and iOS workspace metadata were discarded. `make lint-style` passed with
465 warnings and zero serious violations under the repository configuration.
An additional explicit file list included `AppIOSTests`, outside `.swiftlint.yml`.
It reported a type body length error on `IOSDocumentSceneControllerTests`,
which came unchanged from #344.

Commit `df313285` merged `main` at `c8eda469a28c9f457c3e6eb58aaa18e139c6b727`
into the first candidate. Its tree matches the output of
`git merge-tree --write-tree c8eda469 6c61eb4f`.
The 149 focused tests and the initial wall-time comparison used the first
candidate. The path query follow-up below used the merge with `main`.

On the merged sources, `make test` passed PreviewKit (265 tests, three skipped)
and stopped in EditorKit (650 tests, seven skipped) when timing checks for
Replace typing, image folding and link folding exceeded their limits. All
five tests in those three classes passed in isolation with the same build.
Separate runs passed for MarkdownCore (563), WorkspaceKit (466, one skipped),
SyntaxKit (66), WorkspaceCore (36), the tooling and sandbox checks, and all
301 preview tests. The aggregate run remains a failure.

## Measurement scope

The [release typing gate](../release-performance.md) measures a physical
keystroke through presentation on screen in under 16 ms. The SwiftPM typing
probe times `EditingBehaviorsSupport.handleProposedChange` on `Fixtures/large-1mb.md`.
It bypasses the coordinator's trigger check, asynchronous completion, the popup,
layout and display. The separate completion probe measures engine queries and
workspace metadata. Neither measurement establishes end-to-end typing latency.
The release gate stays open.

The Debug EditorKit filter passed 32 tests. Its five handler checks all returned
the expected native-input decision. Each entry is the maximum in one run.

| Handler | Calls | Maximum (ms) |
| --- | ---: | ---: |
| Markdown `a` | 200 | 0.002 |
| Markdown newline | 200 | 0.018 |
| Markdown `(` | 50 | 1.143 |
| MDX `a` | 200 | 0.003 |
| MDX `<` | 50 | 0.341 |

## Release completion comparison

The [raw samples](../evidence/2026-12-15-completion-integration/samples.tsv)
retain all 800 observations across 20 workloads. Each row gives 20 consecutive
samples for one arm and workload in nanoseconds, grouped by invocation in sets
of five. Selected medians and maxima below are in milliseconds. `fixture` uses
the 1 MiB file with an MDX import and component prefix. `end` moves the query
to the end of that document. The path queries use 10,000 permuted Markdown paths.

| Workload | #387 median | Combined median | #387 max | Combined max |
| --- | ---: | ---: | ---: | ---: |
| `imports-fixture` | 0.0420 | 0.0398 | 0.1755 | 0.6078 |
| `component-fixture` | 0.0775 | 0.0837 | 0.5607 | 1.9285 |
| `refresh-fixture` | 4.6163 | 4.3233 | 18.4175 | 53.3535 |
| `end-fixture` | 2.1278 | 1.2785 | 9.0130 | 90.4624 |
| `paths-10000-` | 12.4379 | 11.1733 | 42.8777 | 59.6747 |
| `paths-10000-po` | 13.2326 | 19.9137 | 49.5423 | 132.5788 |
| `paths-10000-ps7` | 11.5436 | 19.5638 | 56.5795 | 82.6506 |
| `paths-10000-none` | 6.1195 | 5.5336 | 25.6555 | 30.1051 |

The combined `po` and `ps7` medians rose by about 51% and 69%. The one-minute
load average ranged from 174.20 to 225.40 at process starts. Both arms showed
large outliers. The original probe measured only wall time.

## Path queries after merging main

The earlier 51% and 69% increases did not recur under low scheduler noise.
On December 15, a separate probe compared #387 (`395d040b`, A) with the
integration after merging main (`df313285`, B). The MarkdownCore source tree
at `40df8a9e` has the same Git ID, `633becb80b597d2a2d59b5ed0661510f010428bd`.
It used the [original path workload](../evidence/2026-12-12-completion-scaling/Probe.swift)
with 10,000 paths, multiplier 7,919, recent ID `filePath:posts/7.md` and inputs
`[link](./po` and `[link](./ps7`. All 50 ordered results matched across arms,
including IDs, kinds, labels, insertions, details and UTF-16 ranges. Every
timed call checked equality with its reference result outside the timed region.

The destination context returns before the fence checks. Only the language
branch calls `languages(keeping:)`. In the two probe object files, the ARM64
instruction bytes for the ranking initializer, `add`, its specialized `offer`,
`fuzzyMatches` and `results` matched exactly. Their relocation targets matched
after normalizing the two module names and private symbol discriminators.

Both sets of unmodified engine sources and their local dependencies were
compiled separately as `BaselineCore` and `CombinedCore` with Swift 6.4,
`-swift-version 6 -O -whole-module-optimization -target arm64-apple-macosx14.0`.
One executable linked both modules and ran the queries on one thread. It warmed
up four blocks and measured 64, alternating ABBA and BAAB every two blocks
and reversing query order each block. Each call to `complete` used
`CLOCK_PROCESS_CPUTIME_ID` inside `CLOCK_UPTIME_RAW` wall timestamps.
The gap includes time off CPU and clock overhead. The original run has no
CPU samples from which to reconstruct its exact scheduling delays.

The [raw blocks](../evidence/2026-12-15-completion-integration/path-queries.tsv)
give CPU time, wall time and the change in involuntary context switches
(`nivcsw`) in execution order. Under contention the first run used default
priority and the second used user-interactive QoS. The two paced runs kept
that QoS and slept 16 ms (`paced`) or 100 ms (`sparse`) before each call,
outside timing. The table pools these four runs, 512 calls per arm per query.
Times are medians in milliseconds. Paired change is the median of the
within-block ratios of B to A totals, expressed as a percentage change.

| Query | A CPU | B CPU | Paired CPU change | A wall | B wall | A wall minus CPU | B wall minus CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `po` | 7.086 | 6.949 | −0.55% | 18.681 | 18.325 | 11.366 | 10.655 |
| `ps7` | 6.162 | 6.108 | +0.15% | 15.041 | 16.179 | 9.012 | 10.098 |

In 2,016 of the 2,048 calls, the gap exceeded 5% of wall time. The slowest
`ps7` call on B took 727.679 ms of wall time and 5.936 ms of process CPU.

The fifth run (`quiet`) repeated the default probe after a four-second
interval with 21% CPU idle. The low-noise subset required **all four calls**
in a block to have an absolute wall–CPU gap at most 5% of wall time.
For each query, 26 of 64 blocks qualified, giving 52 calls per arm. The
individual medians and the paired changes describe different summaries.

| Query | A wall (ms) | B wall (ms) | Paired wall change | Paired CPU change |
| --- | ---: | ---: | ---: | ---: |
| `po` | 5.947 | 5.955 | −0.78% | −0.67% |
| `ps7` | 5.121 | 5.179 | −0.14% | +0.04% |

Including all 64 blocks in the fifth run gave paired wall changes of −0.78%
and −0.71%, respectively. Neither query showed a material ranking regression.
Scheduler contention is consistent with the earlier spread. These results
cover engine calls only.

## Reproduction

Use a separate output directory for each arm. The `out` variable below points
to that directory. Run the package filters from the checkout root.

```sh
swift test --package-path Packages/MarkdownCore --scratch-path "$out/core" \
  --disable-index-store --jobs 1 \
  --filter 'Completion|MDXImport|MarkdownFence|MarkdownEditing|CheckboxEditing'
swift test --package-path Packages/EditorKit --scratch-path "$out/editor" \
  --disable-index-store --jobs 1 \
  --filter 'Completion|MarkdownFenceScannerStorage|EditorProgrammaticWriterActivationTests/testStaleSecondCoordinatorPreflightsEveryProgrammaticTextMutation|EditingBehaviorsSupportTests/test.*HotPath'
swift test --package-path Packages/WorkspaceKit --scratch-path "$out/workspace" \
  --disable-index-store --jobs 1 -c release --filter CompletionWorkspace
```

Use the [December 12 Swift probe commands](2026-12-12-completion-scaling.md#reproduction)
with `Probe`, `Parity` and `CheckInputs` in the `swiftc -O` loop.
Run `Parity` and `CheckInputs` once per arm. Save the two `Parity` outputs as
`baseline.txt` and `combined.txt` in a scratch directory and check the exact
change there with Python 3.

```python
from pathlib import Path
import re

typed = rb"language\tlanguage:sw\tsw\tsw\t~\t([0-9]+)\t2\x1f"
following = rb"(?=language\tlanguage:swift\tswift\tswift\t~\t\1\t2\n)"
rest, count = re.subn(typed + following, b"", Path("combined.txt").read_bytes())
assert count == 300 and rest == Path("baseline.txt").read_bytes()
```

From the checkout root run `Probe` in baseline, combined, combined, baseline
order twice. Each invocation checks output equality, warms up and records five
timed samples per operation in nanoseconds.
