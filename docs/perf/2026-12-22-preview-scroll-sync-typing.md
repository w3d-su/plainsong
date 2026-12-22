# Typing with preview scroll sync attached, main against PR #346

- Date: 2026-12-22 (UTC+8)
- Commit: main `2d7fdfb00d3c4b4a3db8f5e26372a09854e63bc7` (A) and PR #346
  `a68bacd3ffa86e1e92c25815c198c8de8014fca2` (B). A is B's merge base.
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Apple M1 Pro, 16 GB, AC
  power. arm64 Release with testability; the build logs show `-O` and whole-module
  optimization.
- Fixture: `Fixtures/large-1mb.md`, against the 16 ms typing budget in the
  [release performance gates](../release-performance.md).
- Procedure: 32 fresh processes, 16 per build, in four blocks
  (`ABBABAAB BAABABBA ABBABAAB BAABABBA`) under the shared test lock. Commands below.
- Result: no typing regression found. All 96 test invocations passed. In the added
  probe, 18 of 1,920 updates reached 16 ms on each build. Physical key-to-screen
  latency was not measured, so **the release typing gate remains open**.

This follows the [2026-12-12 comparison](2026-12-12-preview-checkbox-selection.md),
which measured `75ef6453`, before the merge with main and the recheck after writer
activation.

## Why a separate probe

PR #346 stops sending the caret's line to the preview on every selection change. The
shipped hosted probe mounts the editor without a scroll proxy, so it never runs that
code on either build. The added probe attaches the scroll and command proxies as
`WorkspaceDetail` does and types on the fifth line of a 1 MiB document with the
first line at the visible top.

Each launch makes 120 edits, 60 ms after the previous update settles: insert `x`, insert
a newline, then delete both, 30 times. An update covers the input handler, a yield
and layout. The probe checks that all 120 edits were published and that the
text ends unchanged. It counts scroll targets but mounts no preview, so the cost of
delivering them to WebKit is excluded from A.

Main sent 152 scroll targets for the 120 edits in every launch. PR #346 sent none.

## Added probe

Times are milliseconds. The paired change is the median of B minus A over 16 adjacent
launch pairs, using each launch's median. The interval is the 95% sign-test interval for
that median. It is descriptive, since launches on a shared Mac may be correlated.

| Update | A median / p95 / max | B median / p95 / max | Paired change | Interval | B slower | A ≥16 | B ≥16 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Insert `x` | 9.522 / 14.003 / 24.390 | 9.136 / 13.685 / 35.266 | −0.489 | −1.158 to +0.485 | 5/16 | 6/480 | 5/480 |
| Newline | 6.974 / 12.833 / 18.573 | 6.860 / 13.472 / 23.921 | +0.118 | −0.706 to +0.725 | 8/16 | 6/480 | 10/480 |
| Delete | 8.331 / 12.553 / 18.117 | 8.289 / 12.878 / 18.611 | −0.025 | −0.438 to +0.726 | 7/16 | 6/960 | 3/960 |

| Handler only | A median / max | B median / max | Paired change | Interval | B slower |
| --- | ---: | ---: | ---: | ---: | ---: |
| Insert `x` | 2.139 / 6.818 | 2.091 / 4.457 | −0.046 | −0.080 to +0.071 | 6/16 |
| Newline | 1.724 / 5.203 | 1.692 / 5.035 | −0.030 | −0.543 to +0.209 | 8/16 |
| Delete | 2.017 / 9.616 | 1.994 / 5.940 | −0.031 | −0.096 to +0.050 | 6/16 |

Every interval includes zero. The data cannot rule out a change smaller than about 1 ms.
The slowest update on each build (35.266 ms on B, 24.390 ms on A) was the first edit
after the document opened.

## Shipped probes

No sample reached 16 ms on either build.

| Hosted input | A median / max | B median / max | Paired change | Interval | B slower |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary | 5.191 / 7.126 | 4.890 / 5.964 | −0.437 | −1.304 to +0.165 | 6/16 |
| Pair | 3.463 / 4.547 | 2.139 / 4.278 | −0.371 | −1.885 to +0.356 | 6/16 |
| Marked maximum | 5.429 / 11.384 | 5.452 / 5.978 | −0.069 | −1.431 to +0.438 | 8/16 |

The synchronous editing-behavior maximum was 0.306 ms on A and 0.328 ms on B.

The one-minute load average at launch ranged from 4.4 to 13.8. No launch was removed. Two
earlier launches, one per build at loads of 26 and 32, only checked that the probe ran
and are not included.

## Reproduce

Copy [the probe](../evidence/2026-12-22-preview-scroll-sync-typing/PR346TypingProbe.swift.txt)
into `PerformanceTests/PR346TypingProbe.swift` in a checkout of each commit. Its SHA-256 is
`f236c8a0ed87558150f042a63612af7a13b171e9cd7edf813e488959fd3b8824`. It is archived as run
and is not part of any test target. Build each checkout with its own `DD`, then run the
second command once per letter in the sequence.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -derivedDataPath "$DD" \
  -destination 'platform=macOS,arch=arm64' -jobs 6 ONLY_ACTIVE_ARCH=YES \
  ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf build-for-testing
xcodebuild test-without-building -xctestrun "$DD"/Build/Products/PerformanceTests_*.xctestrun \
  -derivedDataPath "$DD" -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testPR346ScrollSyncedTypingProbe
```

[Every sample, in launch order](../evidence/2026-12-22-preview-scroll-sync-typing/samples.json).
