# PDF and Print page planning on December 12, 2026

The [indexed layout](../decisions/2026-12-12-pdf-page-planning.md) reduced
Print planning for `Fixtures/large-1mb.md` from 13.59 ms to 0.42 ms. A one-page
document was effectively unchanged. Only the three largest synthetic
prose and alternating-width cases met the requested 100× target.

The timed operation is `ExportPDFPagePlanner.plan`. Rendering, DOM measurement,
WebKit capture, joining and printing are outside that interval. The
[release gates](../release-performance.md) have no separate planning budget.
The results leave typing, highlight, preview render, open and RSS gates unassessed.

## Method

- Baseline commit `109a5f0d16fb79661f11a60bd222cdedbbbf4d80`. The local candidate's
  `git diff --cached -- Packages/PreviewKit/Sources | git hash-object --stdin`
  produced `cd971bfd73f1a180771b09949df0028d8f12baab`.
- Apple M1 Pro, arm64, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4.
  Both versions used `swift build --package-path Packages/PreviewKit -c release`
  and an external `swiftc -O` driver linked with the release objects.
- The geometry driver used the Debug export controller, an 800 × 600 web view,
  the bundled preview, a nonpersistent store, light theme and remote images off.
  After the render and HTML export barrier it applied the overflow style, settled
  geometry and measured spans, extents, baseline, painted bottom and bottom inset.
  Both binaries used the same saved values. The repeated fixture joins four
  copies of `large-1mb.md` with two newlines between copies.
- `python3 compare.py` ran seven pairs, alternating which binary started first.
  Each process ran a warm-up batch and one measured batch of the same size.
  Divide the elapsed `DispatchTime` interval by the batch size. The tables give
  the median of seven per-call values in milliseconds and the ratio of medians.
  Fixture loading and the final page digest are outside the timed loop. The
  shared Xcode test lock was held for the comparison.

## Measured document geometry

All five measurements have an 800 pt baseline and no overflow extents. Print
uses an imageable height-to-width ratio of 1.29. PDF uses `nil`.

| Fixture in `Fixtures/` | Mode | Spans | Pages | Batch | Before ms | After ms | Speedup |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `meeting-notes.md` | Print | 21 | 1 | 12,000 | 0.000843 | 0.000823 | 1.02× |
| `perf-100kb.md` | Print | 1,112 | 27 | 600 | 0.040196 | 0.013528 | 2.97× |
| `perf-500kb.md` | Print | 6,114 | 149 | 60 | 0.878819 | 0.088812 | 9.90× |
| `large-1mb.md` | PDF | 26,757 | 51 | 40 | 1.250286 | 0.264702 | 4.72× |
| `large-1mb.md` | Print | 26,757 | 708 | 8 | 13.592239 | 0.418469 | 32.48× |
| Four copies | PDF | 107,046 | 202 | 2 | 16.588959 | 1.269625 | 13.07× |
| Four copies | Print | 107,046 | 2,833 | 1 | 211.189917 | 2.336209 | 90.40× |

All measured documents kept their page counts, widths, scales and trailing
page counts. On the 500 KB Print case the break at 53,346.96484375 pt moved
0.109375 pt to the start of a line. The other timed document plans matched
exactly. The four-copy Print case ranged from 1.83 to 2.66 ms on the candidate.

## Generated geometry

| Rows | Mode | Pages | Batch | Before ms | After ms | Speedup |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 2,000 prose | Print | 59 | 70 | 0.135665 | 0.019202 | 7.07× |
| 100,000 prose | Print | 2,942 | 1 | 285.712667 | 1.510875 | 189.10× |
| 2,000 alternating | Print | 2,000 | 4 | 10.378750 | 0.532896 | 19.48× |
| 16,000 alternating | Print | 16,000 | 1 | 661.365125 | 5.532542 | 119.54× |
| 16,000 alternating | PDF | 16,000 | 1 | 667.256500 | 5.626625 | 118.59× |
| 16,000 nested | Print | 251 | 1 | 42.137375 | 1.159458 | 36.34× |

Use this input generator outside the timed loop. For prose pass `false` for
both flags. The nested case uses an extent on every row plus a parent with
`maxX` of 1,100 covering the whole document.

```swift
import Foundation
import PreviewKit

typealias Planner = ExportPDFPagePlanner

func fixture(rows: Int, alternating: Bool, pdf: Bool) -> () throws -> Planner.Plan {
    let size = CGSize(width: pdf ? 50_000 : 1_800, height: CGFloat(rows * 30))
    var spans: [Planner.Span] = []
    var widths: [Planner.WidthExtent] = []
    for index in 0 ..< rows {
        let top = CGFloat(index * 30)
        spans.append(.init(minY: top, maxY: top + 24))
        if alternating && index % 2 == 1 {
            let right = pdf ? 50_000 : CGFloat(1_200 + index % 500)
            widths.append(.init(minY: top, maxY: top + 24, maxX: right))
        }
    }
    return {
        try Planner.plan(
            contentSize: size, baselineWidth: 800, unsplittable: spans,
            widthExtents: widths, targetAspect: pdf ? nil : 1.29,
            paintedBottom: size.height, bottomInset: 24
        )
    }
}
```

The alternating cases force many separate wide runs. The nested case exercises
overlapping widths. It kept page counts, widths and scales with break changes
of at most 0.48 pt. A large number of extents intersecting every page can still
make each width lookup expensive.

## Clean replay

`REMEASURE=1 bash replay.sh` rebuilt the baseline and applied the package patch
to a fresh archive of the same commit. It regenerated all five geometry files
byte for byte and repeated the seven-pair comparison. Planning `large-1mb.md`
took 1.301 → 0.270 ms for PDF (4.81×) and 13.706 → 0.435 ms for Print (31.52×).
The four-copy Print case measured 215.758 → 2.257 ms (95.58×). The generated
100,000-line case measured 203.07× and the two 16,000-row alternating cases
measured 120.86× and 120.78×. The original run and replay both cleared 100×
on the same three workloads. The tables retain the first run.

## Correctness checks

`swift test --package-path Packages/PreviewKit --filter ExportPDFPagePlanner`
passed 60 tests. The separate seeded driver checked for split, missing and
repeated content, unintended blank pages, width, capture budget and painted
tail. It checked size refusals against the generated boxes and their widths.

| Cases | Valid candidate plans | Verified size refusals | Other failures |
| --- | ---: | ---: | ---: |
| 20,000 ordinary | 20,000 | 0 | 0 |
| 20,000 stress | 14,578 | 5,422 | 0 |
| 100,000 fractional stress | 72,990 | 27,010 | 0 |

The baseline split a row in 2,543 stress cases. The candidate successfully
planned 2,473 of those and reported an oversized box in 70. In a separate
Debug WebKit capture, PDFKit extracted all 500 numbered markers in order,
once each, including a wide code line. PDF produced two pages and the Print
aspect produced 19. This check stopped before the system Print panel.
