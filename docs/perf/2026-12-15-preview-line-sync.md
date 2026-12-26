# Preview editing after a nested list moves

Measured on December 15, 2026 on an Apple M1 Pro with 16 GB of memory, macOS
27.0 (26A428), Xcode 27.0 (27A5194q), arm64. Other builds and tests were running
on this machine. The preview development switch remains off by default.

## Regression

The baseline is the page in #377 at `d0ac2773b6b08ba87ea78cb007277a01393ef1ed`.
Deleting two soft breaks can leave an edited parent's nested list with its old
source lines. A later press can miss its target or write to a different item
with the same text. With `text-edit-session-lines.test.ts` copied into the
baseline, 12 of the 13 cases failed. All 13 passed on the integrated page.
The tests include an earlier render overtaken by another edit, segmented
patches, marked text restoration, and Shift-Return with LF, CRLF and CR.

The hosted regression selects the middle of a three-line item, replaces it
with `X`, waits for the render, and types `Z` in the nested item. With the
baseline bundle, WebKit never entered editing in that item. With the integrated
bundle the source became `"- aXc\n  - sameZ\n- same\n"` with zero refusals.
The same Release test binary ran both pages. To repeat the check, use the
replay directory printed by the script below. The last run leaves the
baseline bundle in that directory.

```sh
test_name=PreviewTextEditSessionHostedTests.testEditingNestedItemAfterParentLosesLinesLeavesIdenticalSiblingAlone
swift test --package-path "$destination/Packages/PreviewKit" -c release --skip-build --filter "$test_name"
git archive HEAD App/Resources/preview | tar -x -C "$destination"
swift test --package-path "$destination/Packages/PreviewKit" -c release --skip-build --filter "$test_name"
```

The fix from #352 was integrated through the downstream pages in order. The
focused test counts at #353, #356, #357, #359 and #374 were 20, 20, 39, 46 and
61 respectively. The final page passed all 461 Vitest tests. Its generated
`bundle.js` grew by 693 bytes to 868,018 bytes. The SHA-256 values are
`5ef2107a29d0a034ff367bbb8e1245c9c6200b33028b144cc3e4df837552b4c6` for
the baseline and `80e25b9e8fba35e5af5ebeb8eaf0abb252e857f6e669f335715669987687c95b`
for the integrated page.

## Release typing diagnostic

Run `bash docs/evidence/2026-12-15-preview-line-sync/replay.sh 0b006b7a` from
the checkout root. The [probe](../evidence/2026-12-15-preview-line-sync/PreviewLineTiming.swift)
builds with optimization and testable imports. Within each comparison only
the shipped preview resources change. Four fresh XCTest processes run the
baseline, integrated, integrated and baseline pages, in that order.

Each process opens `"- parent\n  - same\n- same\n"` in a WKWebView. It alternates
`x` and `臺` at the end of `parent` through `NSTextInputClient.insertText`,
checking the exact source and waiting for the corresponding render after
every insertion. Discard the first six insertions and keep 30 per launch.
Time starts immediately before insertion. The first timestamp follows the
native source write and submission of its render. The second records the
render completion callback. Each row pools 60 observations per page, in ms,
using the median and nearest-rank p95.

| Native revision | Page | Source median | p95 | Max | Render median | p95 | Max |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `eebe8660` | Baseline | 8.637 | 36.790 | 77.721 | 17.204 | 54.264 | 108.126 |
| `eebe8660` | Integrated | 8.204 | 28.773 | 47.553 | 14.096 | 37.324 | 61.064 |
| `0b006b7a` | Baseline | 3.729 | 14.339 | 20.676 | 7.227 | 19.843 | 30.935 |
| `0b006b7a` | Integrated | 3.148 | 12.106 | 27.267 | 6.177 | 19.226 | 42.311 |

The [initial samples](../evidence/2026-12-15-preview-line-sync/before-main.csv)
precede integration with `main` at `c8eda469`. Baseline render medians moved
from 12.955 to 20.796 ms between launches. In the
[repeat on the merged code](../evidence/2026-12-15-preview-line-sync/samples.csv)
both medians and p95s fell, but the integrated page had higher maxima at
both timestamps. The spread across runs limits any inference about speed.
All writes and renders matched the expected source in both comparisons.
It does not exercise a physical keystroke, screen presentation, hardware
Zhuyin or concurrent source-editor typing. The [16 ms release gate](../release-performance.md)
and PT8 in the [preview design](../preview-text-editing-design.md) remain open.
