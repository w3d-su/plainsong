# Completion dismissal and editor input on current main

On December 15, 2026 we compared each Release build of `main` with
the same revision plus PR 387 and the completion dismissal changes. The
[typing gate](../release-performance.md) remains **open**. These diagnostics
end at a scheduled SwiftUI update. The gate requires a physical keystroke
to reach the screen in less than 16 ms with no regression.
Both low-load series on `0ee9e8bb` had higher median ordinary and paired
insertion times on the candidate. The integrated Release run passed all
21 Traditional Chinese Zhuyin scenarios.

## Inputs

The machine was an eight-core Apple M1 Pro with 16 GB of memory, macOS
27.0 (26A428), Xcode 27.0 (27A5194q) and Swift 6.4 arm64. Both builds used
the same `Fixtures/large-1mb.md` and `AppBackedEditorPerformanceTests.swift`.
We verified both files byte for byte. The native test lock serialized the
builds and launches. Other work on the machine could still affect timing.

`main` advanced during verification. A (`base`) is the corresponding
`main` revision in each row. Both integrations used the published PR head
`b14417581ea8a998b15cf046beb654dc58f7b43a` and `git merge-tree --write-tree`.
The original attempt to start the integrated tests stopped at a revision
check before running any cases. We stopped the old paced run before its
first launch and prepared both sides again. The series remain separate.

| Series | A | Integration tree before the local changes |
| --- | --- | --- |
| Consecutive | `c8eda469a28c9f457c3e6eb58aaa18e139c6b727` | `c42a5565bc6b5a072a2b65c5802cb743f64eeddd` |
| Paced | `0ee9e8bbf159c502a4d6d74e43a90e3c43b163d8` | `e9cd1b4408fad55560c464ac0409713a2660199c` |

B (`fixed`) used an archive of the corresponding integration tree with
the four updated EditorKit sources. Their sorted manifest has SHA-256
`7aa7e53e6851bbc90a8a190d76ac2530330c50c93e73948bdfabaaeaea16721d`.
None of those four files changed on `main` since the common ancestor.
Both integrations were conflict-free. The PR branch stayed at `b1441758`.

To reproduce the source inputs, run the following in zsh from a checkout
containing the dismissal changes. Set `out` to an empty absolute directory.
Use the first row's base instead to reproduce the consecutive series.

```sh
base=0ee9e8bbf159c502a4d6d74e43a90e3c43b163d8
review=b14417581ea8a998b15cf046beb654dc58f7b43a
tree=$(git merge-tree --write-tree "$base" "$review")
mkdir "$out/base" "$out/fixed"
git archive "$base" | tar -xf - -C "$out/base"
git archive "$tree" | tar -xf - -C "$out/fixed"
files=(Packages/EditorKit/Sources/EditorKit/{CompletionSupport,MarkdownSTTextView,MarkdownTextViewCoordinator+Input,MarkdownTextViewCoordinator+TextChanges}.swift)
for source in "${files[@]}"; do cp "$source" "$out/fixed/$source"; done
(cd "$out/fixed" && shasum -a 256 "${files[@]}" | shasum -a 256)
```

Use the [Release build and two hosted test commands](2026-12-15-completion-refresh.md#hosted-typing)
from each archive, with separate product directories. The consecutive
and first paced series used ABBA BAAB ABBA order. The first three rows
of each table use one observation per launch, including the maximum of
the marked-text updates. Each theme contributes ten edits per launch.
P95 uses the nearest rank, so it equals the maximum for six or twelve
values. All durations are milliseconds, A → B.

## Consecutive launches

The [12 launches](../evidence/2026-12-15-completion-dismissal/hosted.tsv)
passed both hosted tests each time. One-minute load averages at launch
ranged from 9.31 to 16.13. All five medians rose in this series. The
largest median change was an increase of 0.816 ms for ordinary insertion.
The slowest Standard edit increased by 4.156 ms.

| Operation | Samples per arm | Median | P95 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 6 | 4.4495 → 5.2655 | 5.133 → 6.347 | 5.133 → 6.347 |
| Paired insertion | 6 | 4.7750 → 5.2830 | 6.131 → 8.021 | 6.131 → 8.021 |
| Longest marked-text update | 6 | 5.2765 → 5.6905 | 7.206 → 7.834 | 7.206 → 7.834 |
| Standard | 60 | 2.7910 → 2.8355 | 4.759 → 4.758 | 5.008 → 9.164 |
| Glacier Glass | 60 | 2.5755 → 2.8140 | 4.252 → 4.392 | 5.272 → 5.560 |

## Paced launches on `0ee9e8bb`

We used the earlier criterion of a one-minute load average at or below
eight on this eight-core Mac. In the first attempt the readings ranged
from 31.51 to 52.38 over 150 seconds, so we released the lock without
launching a test. On the next attempt we waited at least 15 seconds
between launches and took two one-second CPU idle readings with
`iostat -c 3 -w 1 -n 0` before checking `uptime`. We checked again
after eight seconds when the load was too high. The launch threshold
limits contention without excluding other activity during each test.

In the [first paced series](../evidence/2026-12-15-completion-dismissal/paced.tsv),
12 of 12 launches met the criterion and passed both tests. Load ranged
from 4.76 to 7.93 and the CPU idle readings ranged from 56% to 77%.
Ordinary and paired insertion medians rose by 0.0820 and 0.0895 ms.
The longest ordinary insertion rose by 0.612 ms and the slowest Glass
edit by 0.123 ms. Marked-text, Standard and Glass medians fell.

| Operation | Samples per arm | Median | P95 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 6 | 4.2370 → 4.3190 | 5.135 → 5.747 | 5.135 → 5.747 |
| Paired insertion | 6 | 4.8630 → 4.9525 | 6.074 → 5.675 | 6.074 → 5.675 |
| Longest marked-text update | 6 | 5.5860 → 5.1575 | 6.967 → 6.253 | 6.967 → 6.253 |
| Standard | 60 | 2.8470 → 2.8270 | 5.034 → 4.815 | 9.204 → 4.960 |
| Glacier Glass | 60 | 3.0285 → 2.7870 | 4.810 → 4.770 | 5.096 → 5.219 |

### Reverse order

To check the two median increases we ran the [same products in reverse
order](../evidence/2026-12-15-completion-dismissal/reverse.tsv), BAAB ABBA
BAAB. Again, 12 of 12 launches met the criterion and passed both tests.
Load ranged from 4.72 to 7.79 and CPU idle readings from 50% to 76%.
Load rose before the final launch. We released the lock after waiting
90 seconds, kept the first eleven results and resumed at launch 12
when load fell below eight. That launch recorded the slowest marked-text
update. Both insertion medians rose again.

| Operation | Samples per arm | Median | P95 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 6 | 5.1390 → 5.6720 | 6.496 → 6.397 | 6.496 → 6.397 |
| Paired insertion | 6 | 4.5390 → 5.3165 | 5.689 → 5.973 | 5.689 → 5.973 |
| Longest marked-text update | 6 | 5.8750 → 5.6890 | 8.443 → 8.689 | 8.443 → 8.689 |
| Standard | 60 | 2.8975 → 3.0610 | 5.149 → 5.970 | 8.519 → 7.492 |
| Glacier Glass | 60 | 2.8055 → 3.1635 | 5.036 → 4.773 | 5.217 → 5.143 |

### Both low-load series

This table pools the raw observations from the 24 launches on `0ee9e8bb`.
It excludes the consecutive series on the earlier baseline.

| Operation | Samples per arm | Median | P95 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 12 | 4.6195 → 5.1250 | 6.496 → 6.397 | 6.496 → 6.397 |
| Paired insertion | 12 | 4.8335 → 4.9690 | 6.074 → 5.973 | 6.074 → 5.973 |
| Longest marked-text update | 12 | 5.6535 → 5.4080 | 8.443 → 8.689 | 8.443 → 8.689 |
| Standard | 120 | 2.8670 → 2.9150 | 5.149 → 5.146 | 9.204 → 7.492 |
| Glacier Glass | 120 | 2.8615 → 2.8900 | 4.875 → 4.773 | 5.217 → 5.219 |

Ordinary insertion rose by 0.5055 ms at the median and paired insertion
by 0.1355 ms. Both maxima fell. The median of the longest marked-text
updates fell by 0.2455 ms while the worst update rose by 0.246 ms.
The theme medians changed direction between series. The ten edits in one
launch share an app process. Each arm has only twelve independent launches.
These measurements compare the full integrated PR with `main`, so they
cannot isolate the cost of the four dismissal changes.

All hosted observations stayed below 16 ms. The repeated insertion
increases still warrant investigation before release. This machine had
no physical input-to-display measurement. Keep the gate open until a
publishable revision meets both the latency and no-regression requirements.

## Reproducing the completion failures

The original `b1441758` sources failed seven cases with 22 assertions in
two independent Release builds. The first used the PR worktree, the
second a clean archive with the same new tests. We reproduced cancellation
with an open list, a dropped trigger, loss of editor focus, key-window
loss and detachment, a rejected second edit range, immediate closure on
`)` and `>`, and Backspace filtering. The cancellation case cancels the
current background query directly. It exercises the failure branch
without relying on a specific race between two native commands.

The first fix required the editor's window to be key. In command-line
XCTest, `makeKeyAndOrderFront` alone could leave the editor inactive.
That run failed 16 assertions, including two writer checks that never
reached preflight. The tests now designate the window's key status and
give the text view first responder. They still use the native completion
window and move focus to an actual search field. We also test a real
nonempty selection with no insertion point, repeated blockquote markers,
and an inactive window. All 60 selected non-opt-in Release tests passed
on the corrected PR sources.

An additional diagnostic in the `0ee9e8bb` integration sent a Return
key-down event through `NSApplication.shared.sendEvent` without yielding
after insertion of the delimiter. With the list still open, Return
completed `[link](p` to `[link](post.md`. Immediately after `)` and `>`,
Return inserted a newline after `[link](p)` and `<Card>` respectively.
The native text, model and caret matched in all three cases. This
separate probe is excluded from the suite counts.

## Traditional Chinese input

The project harness activated `com.apple.inputmethod.TCIM.Zhuyin` and
posted events to its own test process. The five Release tests passed,
including the event-posting check and 21 scenarios across folded text,
links, images and the open completion list. The new scenario starts with
language suggestions for `` ```sw ``. It verifies that the list closes
as composition begins, checks ㄊ, ㄊㄞ and 台 or 臺, then checks the
committed text and caret. The harness restores the original input source.
The integrated Release build based on `0ee9e8bb` passed all 65 selected
tests with no skips. That run repeated all 21 Zhuyin scenarios and all
seven cases that had failed on `b1441758`. Both input-method runs used
synthetic key events. They cannot measure physical keyboard or display
latency.

```sh
PLAINSONG_RUN_ACTUAL_IME=1 swift test --package-path Packages/EditorKit \
  --scratch-path "$out/editor" --jobs 4 --disable-index-store -c release \
  --filter 'WYSIWYGActualIMEEventGateTests/testActual(Zhuyin|IMEEventPosting)'
```

To include the same eight test files in the integrated build, start with
the second row's archive and four source files as described above. Run
the commands from the PR worktree. The test manifest in this order has
SHA-256 `62f48e8818ef9f892877c20a1616300fbe4263f7b950564044a2e5240ab9e37c`.

```sh
tests=(
  Packages/EditorKit/Tests/EditorKitTests/CompletionSupportTests.swift
  Packages/EditorKit/Tests/EditorKitTests/EditorDocumentBindingLifecycle{,+Completion,+CompletionDismissal}Tests.swift
  Packages/EditorKit/Tests/EditorKitTests/EditorProgrammaticWriterActivationTests.swift
  Packages/EditorKit/Tests/EditorKitTests/WYSIWYGActualIMEEvent{Fixtures,GateTests,Harness}.swift
)
for file in "${tests[@]}"; do cp "$file" "$out/fixed/$file"; done
(cd "$out/fixed" && shasum -a 256 "${tests[@]}" | shasum -a 256)
(cd "$out/fixed" && PLAINSONG_RUN_ACTUAL_IME=1 swift test \
  --package-path Packages/EditorKit --scratch-path "$out/integrated-editor" \
  --jobs 4 --disable-index-store -c release \
  --filter 'Completion|EditorDocumentBindingLifecycleTests|EditorProgrammaticWriterActivationTests|EditingBehaviorsSupportTests/test.*HotPath|WYSIWYGActualIMEEventGateTests/testActual')
```

## Local verification

The following checks used the PR sources with the dismissal changes.
`make format` ran on an isolated copy to keep unrelated SwiftLint fixes
out of this work. `make lint` passed. The 466 warnings matched the previous
run by file and rule, with zero serious violations.

```sh
make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1 \
  PACKAGE_TEST_OUTPUT="$out/packages" XCODE_DERIVED_DATA="$out/debug" \
  XCODE_ARTIFACT_DIR="$out/artifacts"
```

The six Debug packages recorded 1,958 passes, 12 skips and zero failures.
The EditorKit count includes the new opt-in test as a skip. The explicit
Release input-method run above covers it separately. All 135 Python
tooling tests, both signed sandbox probes and all 301 preview tests passed.

| Package | Reported | Skipped |
| --- | ---: | ---: |
| PreviewKit | 265 | 3 |
| EditorKit | 653 | 8 |
| MarkdownCore | 488 | 0 |
| WorkspaceKit | 463 | 1 |
| SyntaxKit | 66 | 0 |
| WorkspaceCore | 35 | 0 |

The Debug app bundle had 1,250 passes and 14 skips, including passes
for the two workspace search activation tests. Overall `make -k test`
failed with **3,276 passes, 34 skips and three failures** across 3,313
XCTest cases. This count includes the six packages, app, UI and performance
bundles. It excludes the separate Release runs and isolated retries.

The UI bundle passed 30 of 31 cases. The workspace search test
`testShortcutKeyboardActivationAndEscapeTransitions` confirmed the
selected file, editor selection and results activation. It then timed
out at `WorkspaceSearchAcceptanceTests.swift:434` with the Escape
receipt still at `idle`. XCTest spent 10.69 s and 10.18 s synthesizing
the two Escape events. Both intervals included a display lookup warning.
The [earlier local controls](2026-12-15-completion-refresh.md#local-verification)
on `395d040b` and `b1441758` showed the same failure. The cause remains
unresolved. The successful CI run on `b1441758` predates this patch.

The Debug performance bundle had 38 passes, eight skips and two failures.
Both failures came from `WorkspaceSearchPerformanceTests` on 512 KiB files.
The CJK smart-case search took a median 1,161.415 ms against a 150 ms
budget. Dense whole-word rejection with an ASCII suffix took 237.593 ms
against 200 ms. These measure workspace search separately from editor input.

Both cases passed together on an isolated retry with the same Debug
products. The one-minute load average at retry launch was 17.59. The CJK
median was 26.146 ms and the ASCII-suffix median was 5.605 ms. This retry
does not establish the cause of the initial failures or change the full
run's result.

```sh
mkdir -p "$out/search-retry"
suite=PerformanceTests/WorkspaceSearchPerformanceTests
make test-hosted-shard XCODE_DERIVED_DATA="$out/debug" \
  XCODE_ARTIFACT_DIR="$out/search-retry" \
  XCODE_TEST_TARGETS="$suite/testAdmittedCJKFileUnderDefaultSmartCaseStaysWithinBudget $suite/testDenseWholeWordRejectionAtTheAdmissionCapStaysWithinBudget"
```
