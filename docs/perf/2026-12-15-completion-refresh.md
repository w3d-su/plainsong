# Completion during rapid typing

**Historical snapshot of PR #387 at `b1441758`.** The local results below
predate the [PR #395 integration](2026-12-15-fence-completion.md).
At `2a09e3d6`, [the #395 CI run](https://github.com/w3d-su/plainsong/actions/runs/49518234216)
had 15 successful checks and a neutral CodeQL summary. The
[search job](https://github.com/w3d-su/plainsong/actions/runs/49518234216/job/152453149498)
passed all four workspace search UI cases on macOS 15.8.3, including
`testShortcutKeyboardActivationAndEscapeTransitions` in 62.530 seconds.
The earlier failure on macOS 27.0 remains part of the local record.

On December 15, 2026 the median time for a component query near the top of
the 1 MiB fixture was 0.0725 ms with the installed native source and 0.9083 ms
with the text storage string. This measures the engine on two representations
of the same text. It excludes scheduling, window updates and display latency.
The [typing gate](../release-performance.md) remains open.

## Revisions and environment

The hosted baseline is `109a5f0d16fb79661f11a60bd222cdedbbbf4d80`, the
same revision as the [original comparison](2026-12-12-completion-scaling.md).
The candidate was `395d040b2be2bc9545d9873c398c688cabc8bf91` plus the local
review changes published as `b14417581ea8a998b15cf046beb654dc58f7b43a`.
The seven changed production files relative to `395d040b`
have manifest SHA-256
`c1e5e0d74ccb090c6d93e084de6f0f778952adc882bf4e20cd455bf581085490`.
Recreate the fingerprint from a clean `b1441758` checkout with
`git diff --name-only 395d040b b1441758 -- 'Packages/*/Sources/**' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256`.

The Mac had an 8-core Apple M1 Pro, 16 GB of memory, macOS 27.0 (26A428),
Xcode 27.0 (27A5194q) and Swift 6.4 arm64. The Release runs used the shared
native test lock. Other activity on this machine was outside that lock.

## Completion source

The [probe](../evidence/2026-12-15-completion-refresh/StorageProbe.swift)
uses the same import, `<Ca` prefix and `Fixtures/large-1mb.md` as the
original report. It checks that the storage string has neither contiguous
UTF-8 nor a direct UTF-16 pointer. Every query must return the same `Card`
completion. Each round calls storage, native, native, storage. One warm-up
round precedes ten measured rounds. The one-minute load average was 26.79.
The [raw results](../evidence/2026-12-15-completion-refresh/storage.tsv)
give the round, representation and nanoseconds in execution order.

| Source | Samples | Median ms | P95 ms | Maximum ms |
| --- | ---: | ---: | ---: | ---: |
| `NSTextStorage.string` | 20 | 0.908333 | 1.055792 | 1.182209 |
| Native UTF-8 | 20 | 0.072479 | 0.109708 | 0.116042 |

`testCompletionReusesOnlyTheCurrentInstalledSnapshot` separately verifies
that a synchronized editor shares the original UTF-8 buffer. A stale revision
or an unrelated view falls back to that view's text. To repeat the timing,
set `out` to an absolute scratch directory and run the following in zsh.

```sh
swift test --package-path Packages/MarkdownCore --scratch-path "$out/core" \
  --jobs 4 --disable-index-store -c release
products="$out/core/out/Products/Release"
swiftc -O -I "$products" -I Packages/MarkdownCore/Sources/SourceTextBuffers/include \
  -I "$out/core/checkouts/Yams/Sources/CYaml/include" \
  docs/evidence/2026-12-15-completion-refresh/StorageProbe.swift \
  "$products"/{MarkdownCore,SourceTextBuffers,Yams,CYaml}.o -o "$out/StorageProbe"
"$out/StorageProbe"
```

## Hosted typing

Use a separate checkout and `out` directory per revision. Build each once
from its root and run the following two tests together in each launch.
The order is ABBA BAAB ABBA, with A for the baseline and B for the candidate.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$out/host" -parallel-testing-enabled NO -jobs 4 \
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO build-for-testing
uptime
xcodebuild -xctestrun "$out/host"/Build/Products/*.xctestrun \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$out/host" \
  -parallel-testing-enabled NO \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedGlassThemeTypingStaysUnderFrameBudget \
  test-without-building
```

The fixture is `Fixtures/large-1mb.md`. Each launch records one ordinary
insertion, one paired insertion and the longest marked-text update, plus
ten edits each for Standard and Glacier Glass. Each operation ends after a
yield and a SwiftUI layout pass. The theme test asserts the budget only for
Glass. Edits in one launch share process state.

All twelve launches in the [complete series](../evidence/2026-12-15-completion-refresh/hosted.tsv)
passed both tests. They ran from checksum-verified copies of the two Release
product directories under `/private/tmp`. The one-minute load average at
launch ranged from 25.62 to 43.58. Each cell below gives milliseconds for
the baseline followed by the candidate. P95 uses the nearest rank, so with
six samples it equals the maximum. The theme rows pool ten edits per launch.

| Operation | Samples per revision | Median | P95 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 6 | 5.9765 → 5.4840 | 10.622 → 6.414 | 10.622 → 6.414 |
| Paired insertion | 6 | 5.2525 → 5.2760 | 8.219 → 6.066 | 8.219 → 6.066 |
| Longest marked-text update | 6 | 5.6630 → 5.4530 | 6.318 → 6.807 | 6.318 → 6.807 |
| Standard | 60 | 3.9765 → 4.1000 | 10.174 → 5.772 | 13.116 → 9.177 |
| Glacier Glass | 60 | 3.5685 → 3.4945 | 5.991 → 5.355 | 7.213 → 5.949 |

No recorded duration reached 16 ms. Ordinary insertion and Glacier Glass
medians fell. Paired insertion and Standard medians rose by 0.0235 and
0.1235 ms, and the slowest marked-text update rose by 0.489 ms. The load
and the small number of independent launches limit what we can conclude
about regressions. This comparison uses the PR parent. It does not measure
an integration with newer changes on `main`.

**The typing gate remains open.** Repeat the comparison on a quiet machine
and measure physical keystroke to screen on the publishable revision and its
baseline. The programmatic input, marked-text calls and layout pass cannot
establish that latency or confirm real Zhuyin input behavior.
An extra run was reserved for a one-minute load average of 8 or less on
this eight-core Mac. When the shared lock became available the reading was
53.78, so that run did not start.

The [incomplete series](../evidence/2026-12-15-completion-refresh/incomplete.tsv)
preserve all earlier observations separately. The first series stopped after
six complete launches and the theme test of the seventh. The second finished
three launches. The next baseline and candidate processes both stalled in
`dyld` opening a file before XCTest started. Both were stopped. A dash means
there was no observation.

## Correctness

The original head reproduced the lost refresh, closed window, late trigger
and stale insertion after a caret round trip. The final tests also check
task cancellation directly and exercise automatic pairing in a real window.
The original head also exposed fenced metadata
after a BOM, truncated headings containing NUL and offered snippets within a
CRLF. All 488 MarkdownCore and 50 selected EditorKit Release tests passed
after the fixes. The AppKit test typed `(` after `[link]` in a real window,
checked the caret inside the automatic pair and typed `po1` without yielding.
The same popup stayed visible, rejected the stale row and updated the
three-unit replacement range. Typing `z` closed it when no matches remained.

```sh
swift test --package-path Packages/EditorKit --scratch-path "$out/editor" \
  --jobs 4 --disable-index-store -c release \
  --filter 'Completion|EditorDocumentBindingLifecycleTests|EditorProgrammaticWriterActivationTests|EditingBehaviorsSupportTests/test.*HotPath'
```

The original parity probe produced the same 5,603,143 bytes for 7,800 queries,
SHA-256 `5450c41d47bd089334c2d2c03a2c71c9c4ff21ab9717e8ea1a17fc0a23bbdf27`.
`CheckInputs` passed 80,000 generated queries and `Headings.mjs` matched
3,888 plain titles against both JavaScript allocators. The new regression
tests cover the intentionally changed inputs separately.

## Local verification

`make format` ran before the final checks. Unrelated fixes in other targets
were excluded from the patch. `make lint` passed with 466 warnings and zero
serious violations. No dependency or preview bundle changed in this fix.

The combined `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1`
exited 2. The six-package build succeeded, then XCTest could not load
`PreviewKitTests.xctest` from the build directory under Documents. The
executable existed. UI automation timed out during setup, and the Debug app
stalled in `dyld` before the first case. The hosted action was interrupted.
All 301 preview tests passed in the combined run.

The retries use a fresh temporary directory for Xcode test products.
Checksums and symlinks were compared before execution. On the first package
retry Xcode waited for the test-runner connection without launching a case.
That attempt was stopped. Running the same Debug bundles directly in one
lane avoids that dependency. The direct package run was independent of
the hosted test lock. Its wall times are excluded from the Release comparison.

All six Debug test bundles finished with zero failures. The 1,959 reported
tests include 11 skips. The focused Release results above overlap this set.

| Bundle | Reported tests | Skipped |
| --- | ---: | ---: |
| PreviewKit | 265 | 3 |
| EditorKit | 642 | 7 |
| MarkdownCore | 488 | 0 |
| WorkspaceKit | 463 | 1 |
| SyntaxKit | 66 | 0 |
| WorkspaceCore | 35 | 0 |

With `packages` pointing to the temporary package output, the direct checks
use the following commands from the candidate root.

```sh
export PACKAGE_TEST_OUTPUT="$packages" SHARED_PACKAGE_BUILD=1
for package in PreviewKit EditorKit MarkdownCore WorkspaceKit SyntaxKit WorkspaceCore
do
  xcrun xctest "$packages/DerivedData/Build/Products/Debug/${package}Tests.xctest"
done
make -k test-packages-tooling test-packages-sandbox SANDBOX_PROBE_ARGS=--use-tested-workspacekit
```

The first tooling run timed out at the two-second limit in
`test_failed_runner_identity_inspection_closes_before_owned_group_kill`.
That case passed alone and in the full retry. The retry passed all 135
Python tests across four suites (86, 24, 23 and 2), the remaining tooling
checks and both signed sandbox probes for export and single-file saving.

For the hosted retries, `build-for-testing` succeeded with the Debug
`Plainsong` scheme. The product directory was cloned under `/private/tmp`
and `rsync -rcnil` found no differences. `debug` points to the directory
containing that copy of `Build`. Each shard used the project's offline
export recorder and the same `.xctestrun` file. The first app shard stopped
before launching XCTest because `tee` could not open `preflight.log`.
Create the artifact directories before the resource check.

```sh
mkdir -p "$out/app" "$out/ui"
make test-hosted-shard XCODE_DERIVED_DATA="$debug" XCODE_ARTIFACT_DIR="$out/app" \
  XCODE_TEST_TARGETS="PlainsongTests PerformanceTests"
make test-hosted-shard XCODE_DERIVED_DATA="$debug" XCODE_ARTIFACT_DIR="$out/ui" \
  XCODE_TEST_TARGETS=PlainsongUITests
```

The app shard verified 28 required resources. `PlainsongTests` reported
1,264 cases with 14 skips and zero failures. Both offline export tests
executed with the request recorder and passed. `PerformanceTests` reported
48 cases with eight skips and zero failures. These are Debug results.

The separate UI shard ran all 31 cases. Thirty passed.
`WorkspaceSearchAcceptanceTests.testShortcutKeyboardActivationAndEscapeTransitions`
confirmed the target file, selection and search result activation, then
timed out waiting for the search sidebar to report `editor` after two Escape
events. It still reported `idle`. XCTest spent about ten seconds synthesizing
each Escape. The first isolated retry reproduced the same failure using
`XCODE_TEST_TARGETS=PlainsongUITests/WorkspaceSearchAcceptanceTests/testShortcutKeyboardActivationAndEscapeTransitions`.

For a control, we extracted `git archive 395d040b` into a separate directory,
verified the seven original production files against Git and compared the
UI test, search sidebar, key router and package pins with the candidate.
Those four inputs were identical. We built the unmodified PR with the Debug
`Plainsong` scheme and ran the same isolated test. It failed at
`WorkspaceSearchAcceptanceTests.swift:434` with the same `idle` label.
The candidate ran immediately afterward under the same lock, with the
same result. The original case ran for 96.916 s and the candidate for
94.239 s. The failure is reproducible before these review changes. Its
cause remains unresolved. This comparison makes no claim about `main`.

Across the six package bundles, the app, performance and UI shards, the
candidate had **3,268 passes, 33 skips and one failure** in 3,302 Debug
cases. This tally counts each case once, excludes isolated retries and
keeps the failed combined command separate. The local #387 suite failed
on the workspace search UI case.

CI results were unavailable at the time of this run. It did not cover the iOS
simulator, a physical iOS device or the opt-in real input method tests.
