# Completion, workspace metadata and repeated preview headings

On December 12, 2026, requesting MDX component suggestions near the beginning
of the 1 MiB fixture fell from 16.42 ms to 0.069 ms. Moving the caret to the
end gave a smaller improvement, from 17.66 ms to 1.29 ms. Allocating IDs for
4,096 identical headings fell from 482 ms to 0.45 ms. Those ratios apply to
the named operations. The hosted app measurements below show much smaller
changes. The typing gate remains open. The four completion engine files
shrank by 50.3% and first-party production code by 0.25%. The project-wide
targets of 100× faster and half the code remain unmet.

On 2026-12-22 the preview allocator moved to
[#407](https://github.com/w3d-su/plainsong/pull/407). The “Allocate IDs” rows and the
preview source and bundle figures below describe that pull request, not this branch. Both
versions of the allocator assign the same IDs.

## Measurements

Baseline `109a5f0d16fb79661f11a60bd222cdedbbbf4d80` and the implementation
in `395d040b2be2bc9545d9873c398c688cabc8bf91` ran on the same 8-core Apple M1 Pro,
16 GB, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple Swift 6.4 arm64
Release, Node 24.22.1. The SHA-256 of the sorted input manifest of the 15
changed production sources was
`9fe722c8f58de6b30c29323937d5cf9d47872c6946955195721d545ba9ae3b91`.
The generated preview bundle had SHA-256
`74777aa9b7eaf894bfeed283bcf5e76735aea92094587fdecb5883ecd404aafa`.
The Swift completion probe reads a native UTF-8 string. At this revision the
live editor supplied `NSTextStorage.string`, which can require a temporary
UTF-16 buffer for each fence or import scan. The engine timings exclude
that storage conversion, task scheduling and displaying the suggestions.
The [final samples](../evidence/2026-12-12-completion-scaling/final-samples.tsv)
are in execution order within each arm. Timings are medians in milliseconds.
The machine had other background work. The one-minute load average was 246–253
during the Swift probes and 241 during the Node probe. Both ran under the
shared native test lock. The [earlier samples](../evidence/2026-12-12-completion-scaling/samples.tsv)
precede the Unicode title correction. Their production fingerprint was
`e6bcb0e529f4e9e04d37b10d194b93511d9a9e952f9eb0b5969ff145536cbe5f`.
That run had load averages of 69–72 during the Swift probes and 73–107 during
hosted tests. On the same fixture the earlier component and metadata speedups
were 237.64× and 11.39×.

| Operation | Input | Baseline | Candidate | Ratio |
| --- | --- | ---: | ---: | ---: |
| Import names | Short | 0.00740 | 0.01119 | 0.66× |
| Component near top | Short | 0.01113 | 0.01402 | 0.79× |
| Component at end | Short | 0.01081 | 0.01265 | 0.86× |
| Refresh document metadata | Short | 0.00796 | 0.00888 | 0.90× |
| Import names | 1 MiB fixture | 16.232 | 0.04194 | 387.04× |
| Component near top | 1 MiB fixture | 16.416 | 0.06929 | 236.91× |
| Component at end | 1 MiB fixture | 17.658 | 1.286 | 13.73× |
| Refresh document metadata | 1 MiB fixture | 34.935 | 3.188 | 10.96× |
| Import names | Prose | 16.447 | 0.04188 | 392.75× |
| Component near top | Prose | 16.422 | 0.07035 | 233.42× |
| Component at end | Prose | 18.244 | 1.400 | 13.03× |
| Refresh document metadata | Prose | 33.976 | 1.524 | 22.29× |
| Empty path prefix | 20 paths | 0.05783 | 0.02450 | 2.36× |
| `po` | 20 paths | 0.05800 | 0.02648 | 2.19× |
| `ps7` | 20 paths | 0.01094 | 0.00792 | 1.38× |
| No match | 20 paths | 0.00998 | 0.00675 | 1.48× |
| Empty path prefix | 10,000 paths | 55.532 | 5.011 | 11.08× |
| `po` | 10,000 paths | 56.272 | 5.918 | 9.51× |
| `ps7` | 10,000 paths | 24.259 | 4.970 | 4.88× |
| No match | 10,000 paths | 4.511 | 2.778 | 1.62× |
| Allocate IDs | 4,096 unique headings | 0.299 | 0.348 | 0.86× |
| Allocate IDs | 4,096 mixed collisions | 166.040 | 0.603 | 275.51× |
| Allocate IDs | 4,096 identical headings | 482.256 | 0.446 | 1,080.79× |

The short document cases cost about 1–4 μs more. They now include checking fence state and
recognizing a wider range of bindings. On longer inputs the parser avoids
splitting the full source into strings just to inspect 200 lines. Checking
fence state up to the caret still grows with its offset. Finding line endings
or ruling out an unclosed frontmatter block may scan to EOF. Refresh includes
heading extraction for the entire document, with an already built workspace
base. It excludes the 250 ms debounce and disk reads.

The path query walks every candidate, constructs items only for matches and
keeps at most 50 ranked entries. Each accepted item requires a binary search
and at most 49 shifts. The allocator remembers each base's next suffix and
reserves every assigned ID. The heading test measures only this operation in
Node. For a document without duplicate headings, storing suffixes cost
0.049 ms more in this run. The earlier run had the opposite ordering.
Rendering, layout and WebKit are measured separately.

### Lower-load repeat

On December 13 at 00:24 Taipei time, the same executables ran the same
ABBA ABBA sequence under the shared lock. The one-minute load average
was 21.89–23.34. The [repeat samples](../evidence/2026-12-12-completion-scaling/replay.tsv)
include all 23 operations. The table compares both runs on the final source.

| Operation | First run | Repeat baseline ms | Repeat candidate ms | Repeat |
| --- | ---: | ---: | ---: | ---: |
| Imports, 1 MiB fixture | 387.04× | 16.241 | 0.03917 | 414.66× |
| Component near top, 1 MiB fixture | 236.91× | 16.213 | 0.06613 | 245.19× |
| Component at end, 1 MiB fixture | 13.73× | 17.117 | 1.216 | 14.08× |
| Refresh metadata, 1 MiB fixture | 10.96× | 34.473 | 3.057 | 11.28× |
| Empty prefix, 10,000 paths | 11.08× | 54.415 | 4.819 | 11.29× |
| Allocate 4,096 unique IDs | 0.86× | 0.289 | 0.260 | 1.11× |
| Allocate 4,096 mixed collisions | 275.51× | 150.141 | 0.594 | 252.74× |
| Allocate 4,096 repeated IDs | 1,080.79× | 458.544 | 0.448 | 1,024.39× |

## Release checks

The [release budgets](../release-performance.md) apply to app workloads. Two
baseline and two candidate launches ran `PerformanceBudgetTests` and the
public-editor insertion test, in ABBA order. The candidate passed all 16 test
executions. The baseline passed 15 of 16. In the last baseline launch one
visible Markdown highlight took 65.000 ms, exceeding the 50 ms limit. The
table retains that observation. Load averages ranged from 204 to 215.
On December 13, 2026 in Taipei, an isolated retry passed on both arms.
Markdown highlight maxima were 11.535 ms and 11.407 ms. The retry samples
appear separately in the data and do not replace any original observation.

Six more launches per arm ran the insertion test alone, in ABBA BAAB ABBA order.
The first standalone baseline launch exceeded the marked-text frame budget
at 20.499 ms. All six standalone candidate launches passed.
The insertion rows pool the eight observations per arm. Marked text uses
the maximum within each launch. Highlight and settled preview rows pool six
samples per arm. Opening and memory each have two observations per arm.

| Workload | Baseline median | Candidate median | Candidate worst | Check |
| --- | ---: | ---: | ---: | --- |
| Hosted ordinary input, 1 MiB | 6.5405 | 6.6640 | 10.689 | Diagnostic |
| Hosted pair insertion | 6.2590 | 5.9725 | 6.795 | Diagnostic |
| Hosted marked text | 7.0135 | 5.9560 | 10.636 | Diagnostic |
| Visible Markdown highlight | 12.195 | 10.681 | 12.066 | Candidate under 50 ms |
| Visible MDX highlight | 13.409 | 12.456 | 14.643 | Pass under 50 ms |
| End of prose highlight | 31.414 | 27.961 | 34.637 | Pass under 50 ms |
| End of fenced code highlight | 29.061 | 27.946 | 31.406 | Pass under 50 ms |
| Settled Markdown preview, 100 KB | 7.879 | 6.280 | 30.024 | Pass under 100 ms |
| Settled MDX preview, 100 KB | 17.923 | 16.948 | 19.545 | Pass under 100 ms |
| Load and editor paint, 500 KB | 30.957 | 30.483 | 32.055 | Pass under 300 ms |
| Eight sessions, two live webviews, host MB | 208.35 | 212.55 | 221.70 | Pass under 400 MB |
| WebKit helpers, MB | 265.60 | 259.75 | 265.20 | Diagnostic |

The ordinary insertion median rose by 0.124 ms. Paired insertion and
marked-text medians fell. To check ordinary input with more observations, a further 12 launches
ran the hosted theme test in ABBA BAAB ABBA order. Each launch alternated
standard and Glacier Glass in two rounds, yielding ten timed edits per theme.
All 12 theme tests passed. Including the isolated highlight checks, 29 of 29
candidate and 27 of 29 baseline Release executions passed. The standalone
tests ran at load averages of 82–111.
The test enforces the frame budget only for Glass. Each row below summarizes
60 observations from six launches. P95 is the 57th ordered observation.

| Ordinary input, 1 MiB | Arm | Median ms | Mean ms | P95 ms | Max ms | ≥16 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Standard | Baseline | 4.4615 | 5.378 | 10.637 | 32.699 | 2 |
| Standard | Candidate | 4.2565 | 4.423 | 7.935 | 9.596 | 0 |
| Glacier Glass | Baseline | 4.7350 | 4.490 | 6.791 | 8.166 | 0 |
| Glacier Glass | Candidate | 4.1735 | 4.318 | 7.987 | 13.036 | 0 |

The standard median fell by 0.205 ms in this comparison. Before the Unicode
correction it rose by 0.158 ms in the same test. The Glass P95 rose by
1.196 ms in the final comparison. Edits within a launch share process state.
The opposing changes and differing loads mean these observations cannot
exclude a typing regression. They time input through a scheduled SwiftUI
update. A keystroke-to-screen measurement below 16 ms and evidence against
regression remain necessary. The 500 KB test measures paint only. Separate
Debug tests verified first edits and exact saved bytes after opening 1 MiB
English and Traditional Chinese files, both directly and via the sidebar,
and a 10 MiB English file directly. They also verified that edits and
statistics reach the correct session across file switches, cache hits,
two windows and Save As.

## Scope and correctness

| First-party production lines | Baseline | Candidate | Difference |
| --- | ---: | ---: | ---: |
| Four `CompletionEngine*.swift` files, included in MarkdownCore | 620 | 308 | −312 |
| MarkdownCore including the new document scan | 9,226 | 8,941 | −285 |
| WorkspaceKit | 15,061 | 15,018 | −43 |
| EditorKit | 14,410 | 14,447 | +37 |
| Preview source | 5,393 | 5,398 | +5 |
| Entire project | 116,137 | 115,851 | −286 |

The project count uses newline bytes across 670 baseline and 671 candidate
files. Count `.swift`, `.m`, `.mm`, `.h`, `.c`, `.ts`, `.tsx`, `.js`, `.jsx`
and `.css` under `App`, `AppIOS`, package `Sources` and `preview-src/src`.
Exclude app resources, TreeSitter sources, tests, scripts, manifests and
evidence. The engine fell 50.3% and production overall fell 0.25%. Both trees
had zero byte-identical production files, 43 files over 400 lines and 928
nonblank lines participating in identical runs of eight or more trimmed
nonblank lines across files, including first occurrences. This check misses
semantic duplication and does not establish that those lines are removable.
Regression tests add 265 lines, leaving a net reduction of 21 lines across
production and tests. The three raw sample tables, four standalone probes and
documentation increase the total checkout size.

The baseline trapped on `import from "x"` because the end of the clause
preceded its start. The original editor also replaced a newer same-length edit
when accepting an old item. Regression tests cover both cases, moved selections,
superseded requests, binding revocation, frontmatter, fenced examples, CRLF,
the 200-line cutoff, namespaced imports, Unicode spelling, tie order at the
50-item boundary and generated suffix collisions. A deterministic comparison
of 7,800 unchanged queries produced identical 5,603,143-byte outputs, SHA-256
`5450c41d47bd089334c2d2c03a2c71c9c4ff21ab9717e8ea1a17fc0a23bbdf27`.
It compares kind, ID, label, insertion, detail and UTF-16 range in result order.
The intentional parser and heading changes are covered by separate tests.
The [candidate stress probe](../evidence/2026-12-12-completion-scaling/CheckInputs.swift)
checked 80,000 queries across 10,000 generated inputs, including malformed
imports, mixed line endings, combining marks and out-of-bounds cursors. It
verified that replacement ranges ended at the clamped UTF-16 cursor, anchor
IDs were unique by byte spelling and the two import entry points agreed.
Compile it with the same command as `Probe.swift` on the candidate only.

The heading comparison used 36 strings, every ordered pair and three
separators. It exercised all six ATX heading levels, zero to three leading
spaces and CRLF. Of the 3,888 plain-text titles, 618 differed before fixing
Greek final sigma and the U+FEFF and U+0085 word boundaries, including
subsequent suffix collisions. After the fix all anchors matched both the
original and updated JavaScript plugins. A separate rendered Markdown test
checks the same seven examples as the workspace regression test.

The [design decision](../decisions/2026-12-12-completion-scaling.md) explains
which layer owns each check. The lightweight source scan does not parse all
MDX module syntax or render inline markup. Setext headings, multiline imports,
escaped or nested link labels and inline links in heading titles still need
dedicated handling if exact renderer parity is required. An open popup can
also refer to a file renamed elsewhere before the next workspace refresh.
Verifying a live keyboard, IME popup and iOS device remains separate.

## Test runs

The initial combined `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1`
returned 2. The macOS UI runner timed out enabling automation, then XCTest
stalled preparing a session. The hosted run was interrupted. Separate retries
of the UI and performance bundles passed. The final verification used separate
runs on December 12–13. The final `make test-hosted` UI invocation also
timed out before the first case. An isolated `xcodebuild` retry ran all 31
cases. Totals count each suite once and exclude repeated probes.

| Suite | Reported | Passed | Skipped | Failed | Run |
| --- | ---: | ---: | ---: | ---: | --- |
| Six Swift packages | 1,950 | 1,939 | 11 | 0 | `make test-packages` |
| PlainsongTests | 1,264 | 1,250 | 14 | 0 | `make test-hosted` |
| PerformanceTests, Debug | 48 | 40 | 8 | 0 | `make test-hosted` |
| PlainsongUITests | 31 | 31 | 0 | 0 | Isolated `xcodebuild` |
| macOS Swift total | 3,293 | 3,260 | 33 | 0 | Separate runs |
| Preview TypeScript | 301 | 301 | 0 | 0 | `npm test -- --maxWorkers=2` |

The package repeat used `SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1`.
The hosted run used `XCODE_TEST_TARGETS="PlainsongTests PerformanceTests"`.
Run the isolated UI check under the shared lock on an available Mac using
the generated project and the Debug build directory from the hosted run.

```sh
xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug \
  -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$out/debug" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:PlainsongUITests -resultBundlePath "$out/ui.xcresult" test
```

With a test view reporting an active menu, typing `i` after `sw` requested new
suggestions, rejected the old item and accepted `swift` at the new range.
The focused retry passed all 16 `CompletionSupportTests` and the stale-writer
test. The Unicode regression failed in Swift and passed in the preview before
the correction. Afterwards all 17 workspace completion tests passed in
Release. The file-only sandbox probes also passed.

`make lint` found 466 warnings and no serious violations. SwiftFormat
requested zero changes across 1,373 files with two skipped. TypeScript
type checking passed. Two builds using the locked npm dependencies produced
the same preview bundle. All 36 resource checksums matched.

### iOS simulator

On an iPhone 17 Pro simulator running iOS 27.0, the final `make ios-preview`
run passed 251 of 251 app-hosted cases with no skips. All 114 required names
were present. The test bundle contained the expected `bundle.js` digest.
In a fresh test process, `PreviewIOSHostedTests/testBundledKitchenSinkAndMDXStayVisible`
also passed with the production resource lookup as the first controller.
`make ios-test` passed 865 cases, including all 252 required names. The only
skip was the opt-in `IOSReplaceAllMainActorProbeTests` measurement, which
requires `TEST_RUNNER_PROBE_REPS`. Both final iOS runs had input fingerprint
`b697f0471cab4783a9f8b722f53b630af3e464684afdfa950d9cf59ca0ef3bfd`.

Two earlier preview attempts matter for interpreting this result. The first
was interrupted after three HTML export failures. A later run finished 248
of 251 successfully on the earlier source. The CSS injection step missed
the JavaScript reply deadline, and export render and SVG navigation missed
readiness deadlines. The diagnostics preceding `InvalidTransition` identify
the [masked timeout](../decisions/2026-11-15-ios-preview-invalid-transition-is-a-masked-timeout.md).
Source inputs also changed while Xcode collected that failed run's diagnostics.
All five distinct failures passed together on a retry of those same binaries.
One other build was interrupted before testing and a lock admission timeout
started no cases. The fresh final build retained the 8 s readiness and 2 s
JavaScript limits. The cause of the intermittent delays remains unresolved.
No physical device was tested.

To repeat the simulator runs, use `make ios-preview` followed by `make ios-test`
with `IOS_DESTINATION='platform=iOS Simulator,id=<installed device UUID>'` and
an absolute `IOS_OUTPUT_ROOT`. Use the preview receipt's matching DerivedData
directory for the standalone check. Run the `IOSPreview` scheme with
`-only-testing:IOSPreviewTests/PreviewIOSHostedTests/testBundledKitchenSinkAndMDXStayVisible`
and `test-without-building` on the same destination under the shared test lock.

## Wider review

The first-party Swift import graph still has no cycle. Both editors use
MarkdownCore and SyntaxKit. The two workspace adapters use MarkdownCore and
WorkspaceCore. The document scan belongs in MarkdownCore because it needs no
UI objects, filesystem access or workspace authority. Keeping filesystem reads
in the workspace layer preserves the sibling scan's 50-file and 32 KiB limits.

The large sources include the 1,754-line workspace mutation recovery
implementation, 998-line image placement implementation and 997-line external
change handler. Recovery separates pending records, committed cleanup and
indeterminate filesystem identities. Image staging distinguishes owned
artifacts from entries replaced during an operation. External changes track
session and disk event generations. Removing those distinctions to hit a
line quota risks losing user data. The most useful consolidation tests would
inject a crash between each write and publication, replace an image during
cleanup and switch sessions while a disk read is pending.

The [daily interaction measurements](2026-12-01-daily-interaction-latency.md)
also identify idle input, concurrent export and iOS Replace All as independent
latency risks. This comparison exercises completion and the listed hosted
workloads. It provides no new device or export measurements. Review the
overlapping fence-trigger edits on `origin/claude/project-thread-ijuc8a` before
combining the branches.

## Reproduction

Use separate source trees for the baseline and candidate. Run the same
[Swift probe](../evidence/2026-12-12-completion-scaling/Probe.swift) and
[parity probe](../evidence/2026-12-12-completion-scaling/Parity.swift) against
both sets of Release products. The commands use zsh, an absolute `evidence`
directory pointing at the candidate probes and a distinct absolute `out`
directory per arm.

```sh
swift test --package-path Packages/WorkspaceKit --scratch-path "$out/workspace" \
  -c release --filter CompletionWorkspace
products="$out/workspace/out/Products/Release"
for probe in Probe Parity; do
  swiftc -O -I "$products" -I Packages/MarkdownCore/Sources/SourceTextBuffers/include \
    -I "$out/workspace/checkouts/Yams/Sources/CYaml/include" "$evidence/$probe.swift" \
    "$products"/{WorkspaceKit,WorkspaceCore,MarkdownCore,SourceTextBuffers,Yams,CYaml}.o \
    -o "$out/$probe"
done
"$out/Parity" > "$out/results"
(cd preview-src && npm ci)
preview-src/node_modules/.bin/esbuild preview-src/src/heading-anchors.ts \
  --bundle --platform=node --format=esm --outfile="$out/anchors.mjs"
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$out/host" -parallel-testing-enabled NO -jobs 5 \
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES build-for-testing
xcodebuild -xctestrun "$out/host"/Build/Products/*.xctestrun \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$out/host" \
  -parallel-testing-enabled NO -only-testing:PerformanceTests/PerformanceBudgetTests \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```

From the repository root, run `"$out/Probe"` in ABBA ABBA process order.
For each workload, the first call establishes the expected value, a second
warms the path and five timed calls check equality outside the timed region.
This gives 20 samples per arm. The short body is `Hello`, the fixture is
`Fixtures/large-1mb.md` and the prose body repeats a paragraph 20,000 times.
The header includes imports and `<Ca`. The end case adds another `<Ca` after
the body. The path cases use a fixed permutation and one recent ID.

Compare the two result files using `cmp`. Run
`node "$evidence/Headings.mjs" "$baseline/anchors.mjs" "$candidate/anchors.mjs" "$candidate/CheckInputs"`
once. The [allocator probe](../evidence/2026-12-12-completion-scaling/Headings.mjs)
alternates in ABBA ABBA order, asserts identical IDs and checks uniqueness.
The last argument runs the untimed cross-language comparison after sampling.
For the extra hosted insertion runs omit the `PerformanceBudgetTests` filter.
To repeat the isolated highlight check once per arm, use only
`-only-testing:PerformanceTests/PerformanceBudgetTests/testVisibleRangeHighlightUpdateAfterEditStaysUnderBudgetForLargeMarkdownAndMDX`.
For the theme comparison replace both `-only-testing` arguments with
`-only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedGlassThemeTypingStaysUnderFrameBudget`.
Run each standalone input comparison in ABBA BAAB ABBA order with A as baseline
and B as candidate. Keep every printed observation, including values ≥16 ms.
To reproduce the production fingerprint in a clean checkout of `395d040b`, run
`git diff --name-only 109a5f0d 395d040b -- 'Packages/*/Sources/**' 'preview-src/src/**' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256`.
