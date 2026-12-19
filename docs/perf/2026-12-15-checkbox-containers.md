# Nested preview tasks and ordinary typing

On December 15, 2026, the preview click probe found **20 of 20** task states on
`a9b95edb`. The earlier shared helper on `d3789457` found 8 of 20. It returned
no range for the six mixed list and quote cases in each file kind.

## Click accuracy

The [click records](../evidence/2026-12-15-checkbox-containers/clicks.tsv) give
the exact Markdown input as a JSON string, the one-based line emitted by the
bridge, the requested state and the zero-based UTF-16 offsets. `nil` means that
no edit could be made. An independent check decoded each string and counted
UTF-16 code units up to the state of the last task in the fixture.

The probe rendered all ten inputs as Markdown and MDX in the bundled preview
under jsdom. It waited for `renderComplete`, clicked the last rendered checkbox
and passed the `checkboxToggled` line to `MarkdownEditing.previewCheckboxStateRange`.
These fixtures place the intended task last. A separate WKWebView regression
places another `[ ]` after the intended marker and verifies the entire resulting
document and the single revision increment.

The three container tests failed seven assertions with the earlier helper.
The focused rerun passed 25 tests. The Mac app ran nine writeback and integration
tests including the real WebKit click. The iPhone 17 Pro simulator ran 39
controller tests and four range tests, including the original-state undo check.
The preview suite passed 301 tests.

```sh
swift test --package-path Packages/MarkdownCore --filter 'MarkdownEditingTests|PreviewCheckbox'
make test-preview
make test-hosted XCODE_TEST_TARGETS='PlainsongTests/PreviewCheckboxWritebackLineTests PlainsongTests/PreviewIntegrationTests'
```

## Release typing procedure

The comparison used main `c8eda469` and `a9b95edb` on an eight-core M1 Pro
with 16 GiB of memory, macOS 27.0 (26A428) and Xcode 27.0 (27A5194q).
The input was `Fixtures/large-1mb.md`. The [typing budget](../release-performance.md)
is strictly below 16 ms. This measures the normal editor input path, which
does not invoke the task scanner. It cannot establish preview click latency
or physical key-to-screen latency.

For each revision, use a clean source archive, generate the project and build
with pinned packages. The original comparison used one incremental build
directory and copied each Release products directory and its `.xctestrun`
before switching revisions. The source blobs, `PerformanceTests` tree and
package pins were checked against Git. Use absolute paths for `packages`,
`derived` and the saved test plan in `spec`.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  -clonedSourcePackagesDirPath "$packages" -derivedDataPath "$derived" \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -jobs 4 \
  ENABLE_TESTABILITY=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
  build-for-testing
xcodebuild -xctestrun "$spec" -destination 'platform=macOS,arch=arm64' \
  -parallel-testing-enabled NO -derivedDataPath "$derived" \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test-without-building
```

## Release results

All eight relevant launches passed both tests. The [launch rows](../evidence/2026-12-15-checkbox-containers/launches.tsv)
retain the original process numbers from a five-build run. The order was
`main E B F H`, the reverse twice, then the original order. E is the container
change. B, F and H were separate completion and undo comparisons. Main and E
ran byte-identical test executables in [distinct app builds](../evidence/2026-12-15-checkbox-containers/binaries.tsv).
One-minute load at launch ranged from 16.66 to 21.96.

| Metric in ms | Main median | E median | Main maximum | E maximum |
| --- | ---: | ---: | ---: | ---: |
| Ordinary insertion | 5.808 | 4.741 | 5.867 | 5.893 |
| Automatic pair | 5.719 | 5.268 | 6.137 | 6.474 |
| Slowest marked-text update | 6.217 | 5.281 | 8.142 | 5.513 |

Each build ran 24 hosted edits and 2,800 hot-path decisions. The slowest
decision was 0.821 ms on main and 0.219 ms on E. The hosted medians were
lower on E, while its ordinary and pair maxima were 0.026 and 0.337 ms
higher. With four launches per build under load, treat this as a passing
budget check. It does not establish a speedup or rule out a small regression.
