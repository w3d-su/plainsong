# Rechecking the native task writer after activation

On December 15, 2026 the comparison used #389 `f2585937` (B) and the
integration `e40ee845` with the writer fix (F). The SHA-256 of the production
diff `git diff --binary e40ee845 -- App Packages/EditorKit/Sources` is
`6d055e3abd05586253a16d2b58f74a9be825528a093f971812842e66e375ad33`.
B and F differ in the viewport policy and task handling as well as the new
check. The [original five series](2026-12-15-checkbox-undo-integration.md)
remain separate.

## Correctness

During writer activation a test replaced the expected space with uppercase
`X` without advancing the model revision. Seven assertions failed on the
original integration, including the overwrite, publication and Undo entry.
All 52 focused EditorKit tests passed after checking the active storage and
expected UTF-16 target again. The 26 selected Mac tests passed, including
a DOM click with WebKit holding focus, Undo and Redo via the editor responder,
and a marked `ㄊ` surviving a refresh followed by `臺` and the checked task
at revision 2. The manually mounted representable reads the default SwiftUI
enabled state. Live system input and hardware key-to-display checks remain open.

`make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1` passed with
`XCODE_TEST_TARGETS` limited to `PlainsongTests/PreviewCheckboxEditorTests`,
`PlainsongTests/PreviewCheckboxWritebackLineTests`, `PlainsongTests/PreviewIntegrationTests`,
`PlainsongTests/EditorReplaceSingleReplaceAppTests` and the two AppState
preview checkbox writeback tests. All six packages reported 2,069 cases
including 11 skips. The same 26 selected Mac tests, all 303 preview tests,
tooling and both sandbox checks passed. The 30 Debug WYSIWYG insertions
peaked at 1.632334 ms on these sources.

## Replaying the earlier Debug outlier

The initial [45.791 ms miss](../evidence/2026-12-15-checkbox-undo-integration/wysiwyg.tsv)
on `79bede2b` had no thread timing trace. An isolated SwiftPM Debug rebuild
of that revision sampled `CLOCK_THREAD_CPUTIME_ID` immediately outside the
existing wall timer in `EditorReplaceWYSIWYGPerformanceTests`. The first
process built and ran the test. Seven more ran with `--skip-build`.

```sh
swift test --package-path Packages/EditorKit --jobs 2 --disable-automatic-resolution \
  --skip-update --filter EditorReplaceWYSIWYGPerformanceTests
```

All 240 insertions met 16 ms. Wall median, nearest-rank p95 and maximum
were 1.329, 1.635 and 2.079 ms. The slowest insertion used 1.916 ms of
main-thread CPU. A fresh binary and an isolated workload cannot identify
the cause of the original aggregate failure.

## Release measurement

The [1 MiB input procedure](2026-12-15-checkbox-containers.md#release-typing-procedure)
ran on an eight-core M1 Pro with 16 GiB, macOS 27.0 (26A428) and Xcode 27.0
(27A5194q). Both builds used `Fixtures/large-1mb.md`, the pinned packages
in DerivedData, `-jobs 3 ONLY_ACTIVE_ARCH=YES ARCHS=arm64`, and the same
checkout and build paths. The harness copied each saved Release product and
plan to one launch path and checked both binaries and the plan each time.

The [typing gate](../release-performance.md) requires less than 16 ms from
keystroke to screen and no regression. The hosted test covers one ordinary
insertion, a pair and the maximum of four marked-text updates. The other
test covers 700 editing decisions. These are diagnostics for ordinary input.

## Paired Release results

The harness waited for a one-minute load below 8, summed process CPU below
480% and no active compiler or Xcode build before each launch. Each block
also included an independent comparison of two other builds. B and F ran
adjacently, each first four times. The two test binaries had identical
SHA-256 hashes. Launch load was 7.228–7.923 and exit load was 7.251–11.481.
All 16 B/F processes passed both tests. All results are included.

Differences are the median of F minus B within each block, in milliseconds.
The marked measurement is the maximum of the four updates per launch.

| Input | B median | F median | B peak | F peak | Paired difference | F slower |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 5.5255 | 5.4440 | 6.084 | 6.136 | +0.1735 | 5/8 |
| Automatic pair | 3.8510 | 4.2315 | 5.695 | 5.424 | +0.2115 | 5/8 |
| Marked | 5.4985 | 5.5130 | 8.199 | 6.635 | −0.0955 | 4/8 |

The public `MarkdownEditorView` test uses its default command proxy. Its timer
includes insertion, a task yield and layout. The test never clicks a checkbox
or synchronizes two visible panes. The small positive ordinary and pair
differences leave a possible regression open. These samples do not isolate
the writer check, establish a speedup or close the physical typing gate.

### Recorded launches

Times are milliseconds. Decision is the maximum over all five decision
workloads. Launch numbers retain the original four-build order.

| Launch | Arm | Start load | End load | Ordinary | Pair | Marked | Decision |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3 | B | 7.886 | 7.815 | 5.810 | 3.865 | 5.422 | 0.238 |
| 4 | F | 7.815 | 8.390 | 3.385 | 4.775 | 3.942 | 0.252 |
| 7 | F | 7.742 | 9.924 | 5.986 | 3.916 | 5.311 | 0.210 |
| 8 | B | 7.743 | 10.966 | 5.810 | 2.921 | 5.715 | 0.221 |
| 9 | B | 7.384 | 7.251 | 4.156 | 2.840 | 8.199 | 0.201 |
| 10 | F | 7.251 | 7.251 | 5.454 | 3.177 | 6.280 | 0.205 |
| 13 | F | 7.366 | 7.657 | 6.136 | 5.424 | 4.560 | 0.178 |
| 14 | B | 7.657 | 7.657 | 5.965 | 5.141 | 4.352 | 0.253 |
| 17 | F | 7.449 | 7.733 | 4.541 | 4.547 | 5.938 | 0.168 |
| 18 | B | 7.733 | 7.674 | 5.186 | 5.695 | 5.614 | 0.222 |
| 21 | B | 7.780 | 11.481 | 3.516 | 5.578 | 5.508 | 0.211 |
| 22 | F | 7.487 | 10.891 | 5.434 | 5.092 | 5.715 | 0.207 |
| 27 | F | 7.541 | 7.541 | 5.710 | 3.710 | 6.635 | 0.214 |
| 28 | B | 7.541 | 7.417 | 5.241 | 3.570 | 5.112 | 0.226 |
| 31 | B | 7.228 | 9.772 | 6.084 | 3.837 | 5.489 | 0.247 |
| 32 | F | 7.923 | 8.169 | 5.354 | 3.058 | 5.091 | 0.247 |
