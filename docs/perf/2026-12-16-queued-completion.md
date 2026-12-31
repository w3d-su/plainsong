# Queued completion and ordinary typing

The [release typing gate](../release-performance.md) remains open. The hosted
test measures text insertion through a scheduled SwiftUI update and layout.
It does not measure a physical keystroke reaching the display, presentation
of the suggestion window or interaction with the Traditional Chinese Zhuyin
input method.

## Release results

The candidate passed **96 of 96 hosted iterations**. Main passed 94 of 96.
One ordinary insertion on main took 53.681 ms in block 2. One marked-text
update took 98.709 ms in block 3. Both exceeded the strict 16 ms limit.
All measurements, including those two failures, are in the comparison.
Both decision probes passed. Their slowest decisions took 0.243 ms on
main and 0.580 ms on the candidate.

The Main and Candidate columns show the median and maximum in milliseconds
across each build's 96 iterations. For the paired columns, subtract main's
median of eight iterations from the candidate's median in the same block.
Then take the median of the 12 differences and count the positive ones.
The last column repeats this calculation using the first iteration alone.

| Hosted edit | Main (ms) | Candidate (ms) | Paired change (ms) | Slower blocks | First iteration change (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 5.3770 / 53.681 | 5.3575 / 9.073 | −0.16075 | 4/12 | −0.4950 |
| Automatic pair | 5.4585 / 11.478 | 5.4095 / 9.002 | +0.02775 | 6/12 | −0.6195 |
| Slowest marked-text update | 6.0930 / 98.709 | 5.8970 / 11.977 | −0.19600 | 5/12 | −0.1680 |

Ordinary insertion ranged from 1.2305 ms faster to 2.3745 ms slower across
blocks. Automatic pairing changed direction between first iterations and
the full process medians. Other compilers and tests ran on the machine.
The one-minute load average at hosted launch ranged from 144.034 to
257.399. These measurements cannot establish a speedup or rule out a
typing regression. Repeat on a quiet machine and measure physical input,
popup presentation and actual Zhuyin composition before release acceptance.

## Revisions and workload

On December 16, 2026 the baseline was `a7bb06e07df6c9ba88b6199fb91dcdf65894cb73`.
The candidate integrated the changes to PR #395 at
`6b618f6487f0f7b8447fba3f3dd32662e243ba5f` with that baseline. The local
fixes retained #392's nested checkbox implementation, callers, tests and
section 7.3. Git's automatic merge produced the same files as the separately
prepared integration. The comparison includes all of #395 and cannot
isolate this review patch. Both builds used `PerformanceTests` tree
`bf9aae00cd4dafd4602ffcf872019e9c21bc9638` and `Fixtures/large-1mb.md`.

The Release builds used an eight-core M1 Pro with 16 GiB, macOS 27.0
(`26A428`) and Xcode 27.0 (`27A5194q`). At each revision, run the following
from the repository root to identify the Mac build inputs.

```sh
git ls-tree -r HEAD -- App Packages PerformanceTests Fixtures project.yml Package.resolved |
  grep -v '/Tests/' | shasum -a 256
```

| Source manifest | SHA-256 |
| --- | --- |
| Baseline | `56c02c50d19abf4b4aeb8c43af4e42c775362a65a67fe92d844ba666bc880204` |
| Candidate | `f6b68c665106baf48278508fdd2a6aad2296ab3c86998dd15c49103fa55b0b43` |

Use the [Release build procedure](2026-12-15-fence-completion.md#release-procedure)
with `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`, the same source and product paths
and the pinned packages. Save each build's products before switching sources.
The final incremental build used three jobs. The two applications differ.
The test plans, arm64 test instructions and bundled fixture are identical.

## Launch and pairing procedure

The standard macOS launch aborted in Xcode's `IDELaunchServicesLauncher`
with `childPID > 0` before XCTest started. This happened twice for the
Debug app and once for the Release baseline. Both Release archives then
used the same temporary plan change to start the app executable directly.
The [binary fingerprints](../evidence/2026-12-16-queued-completion/binaries.tsv)
include the plan actually used. The original plan's SHA-256 was
`c2f301bfa37332fbf5dff038868ddb009619b34c6a2751607e813cc96dc8ab42`.
The runner checked both executables, the plan, the arm64 test instructions
and the fixture before each launch. The app and test executable hashes
still matched the unmodified archives. No project settings changed.

To reproduce, apply this to a copy of each generated `.xctestrun` beside
its products. Use `PerformanceTests` for Release or `PlainsongTests` for
the selected Debug app tests.

```sh
python3 - "$spec" PerformanceTests <<'PY'
from pathlib import Path
import plistlib
import sys

path = Path(sys.argv[1])
plan = plistlib.loads(path.read_bytes())
target = plan[sys.argv[2]]
host = target["TestHostPath"]
assert host.endswith("/Plainsong.app")
target["TestHostPath"] = host + "/Contents/MacOS/Plainsong"
del target["IsAppHostedTestBundle"]
del target["TestHostBundleIdentifier"]
target["TestBundlePath"] = target["TestBundlePath"].replace("__TESTHOST__", host)
environment = target["TestingEnvironmentVariables"]
environment["DYLD_INSERT_LIBRARIES"] = environment["DYLD_INSERT_LIBRARIES"].replace(
    "__TESTHOST__/Contents/Frameworks/libXCTestBundleInject.dylib",
    "__PLATFORMS__/MacOSX.platform/Developer/usr/lib/libXCTestBundleInject.dylib",
)
path.write_bytes(plistlib.dumps(plan))
PY
```

Run `PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget`
once per build. The [decision probe](../evidence/2026-12-16-queued-completion/decisions.tsv)
checks 700 Markdown and MDX editing decisions per build on the 1 MiB file.
It exercises the editing rules directly. The hosted probe drives the
editor with an ordinary character, an automatic pair and four marked-text
updates. It reports the maximum of those four updates per iteration.

For the [paired measurements](../evidence/2026-12-16-queued-completion/paired.tsv),
shuffle six copies of `[("main", "candidate"), ("candidate", "main")]`
using Python's `random.Random(395).shuffle`. For each arm of each block,
copy its saved products to the same empty launch directory, set `spec`
to the copied plan and run the following command. The `passed` column
records the result of the entire process. An individual failure marks all
eight rows from that process. Each log digest covers that process's combined
standard output and standard error.

```sh
xcodebuild -xctestrun "$spec" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$derived" -test-iterations 8 \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```

## Regression checks

Four new tests failed with the original `6b618f64` production files. Typing
immediately after manual completion failed to enqueue a refresh. Replacing
a running lookup and typing again closed the visible list. Rebinding the
same text or dismantling the editor left a child window attached. Both
scanner indentation modes also accepted the opening line of closed YAML
and TOML frontmatter as a possible fence start.

The cancellation test now submits an explicitly cancelled worker that still
returns a nonempty row. It checks that the coordinator discards the result,
closes the real window and permits reopening. After another request it waits
for a row belonging to the replacement to reach the visible list. It no
longer depends on a second task running before a search through 10,000
paths finishes.

The integration with `a7bb06e0` passed all 400 executions before the final
test change to wait for the replacement row. Each of the 16 tests ran 25
times in a shared Debug test process. The six lifecycle cases include
the real AppKit window, replacing a running query, manual completion followed
by an edit in the same turn, caret movement away and back, Backspace, space,
programmatic marked text, whole-source replacement and teardown.

```sh
export PACKAGE_TEST_OUTPUT="$PWD/build/queued-completion"
make build-package-tests SHARED_PACKAGE_BUILD=1
plan=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["plan"])' "$PACKAGE_TEST_OUTPUT/inventory.json")
suite=EditorKitTests/EditorDocumentBindingLifecycleTests
xcodebuild -xctestrun "$plan" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PACKAGE_TEST_OUTPUT/repeated" -parallel-testing-enabled NO \
  -test-iterations 25 \
  -only-testing:"$suite/testManualCompletionEndsBeforeLookupOnCaretMovementEditsAndComposition" \
  -only-testing:"$suite/testManualCompletionRefreshesBeforeTheDelegateRuns" \
  -only-testing:"$suite/testTypingDuringManualSupersessionRefreshesTheVisibleList" \
  -only-testing:"$suite/testUnownedPopupClosesOnEqualSourceRebindingAndDismantle" \
  -only-testing:"$suite/testCancellingCurrentQueryClosesTheVisiblePopupAndAllowsReopening" \
  -only-testing:"$suite/testCompletionWindowSurvivesRapidTypingAndClosesOnEmptyResults" \
  -only-testing:EditorKitTests/TypedFenceCompletionTests \
  -only-testing:EditorKitTests/CompletionFenceTriggerTests test-without-building
```

## Integration with `a7bb06e0`

The [scoped `make -k test` run](2026-12-15-fence-completion.md#rapid-typing-and-cancellation)
used one package lane at a time and the selected app tests listed below.
It failed. Across the original run and the three remaining packages run
separately, 2,090 package tests passed, 11 skipped and one failed. The
1 MiB continuous Unicode word test in `TextSearchResourceBoundTests` took
3.289 seconds against a 3 second limit. A separate attempt took 3.771
seconds and the repeat of all 575 MarkdownCore tests took 3.659 seconds
for that check. Its result and traversal count assertions passed each time.
The PR leaves the search engine and test unchanged. All 303 preview tests
and the F2, layering and lane checks passed.

The Debug app passed all 12 cases with the direct test plan. They cover
`PreviewCheckboxWritebackLineTests`, `PreviewIntegrationTests` including a
WebKit click in Markdown and MDX, the requested-line and stale-version
checkbox cases from `AppStateTests` and the marked-text command case from
`EditorFindUITests`. The full UI suite was excluded.

The iPhone 17 Pro simulator on iOS 27 passed 38 of 38 selected tests. These
were the six checkbox cases in `IOSDocumentSceneControllerTests`, nine native
`IOSSourceEditorInputTests` and 23 MarkdownCore cases across
`CompletionFenceIntegrationTests`, `CompletionScalingTests`,
`MarkdownFenceScannerOpeningFenceTests`, `MarkdownFenceScannerDifferentialTests`
and `PreviewCheckboxContainerTests`. All 36 resources matched the iOS
acceptance manifest.

The two sandbox tooling tests and export probe passed. The single-file
save probe could not obtain a process ID from `open -W` on three attempts
with this build. It failed again on the `7c74954e` integration. Starting
the signed probe directly and then opening the file via LaunchServices
also failed with error −600. The file grant and save assertions remain
unverified. No production save or sandbox code changed in this patch.

## Later integrations

Main advanced to `7c74954edfa736df6df22da5cc28c71ffc70df33` during the
Release comparison. The automatic merge retained the scalar boundary,
code fence, list and table changes. With the stronger assertion on the
reopened list, the 16 repeated cases passed 400/400 again. A separate
focused run passed 60 EditorKit and 85 MarkdownCore cases, including
`MarkdownEditingCodeFenceTests`, `MarkdownEditingLineEndingTests`,
`MarkdownTableRowStructureTests` and the scanner differential test.
All 597 MarkdownCore tests then passed on this integration, including the
Unicode search test. XCTest reported 1.608 seconds for the entire case.
The original aggregate still failed on its own revision.
The Release numbers, simulator run and hosted Mac app tests are for the
earlier integration with `a7bb06e0`.

After #384 reached `7746177f6fc6df51b08a5518ccba12cd392adfb6`, the automatic
merge kept the new native source cache alongside completion cancellation
on whole-source assignment. A fresh package build passed 169/169 focused
cases, comprising the previous 145 plus the cache, highlight scheduler,
invalidation and presentation mode suites. The presentation mode case
uses simulated marked text. XCTest recorded warnings about reading
`Environment<Bool>` outside an installed SwiftUI view in the Debug
fixtures. The tests cannot establish behavior under a nondefault value
for that environment setting.
