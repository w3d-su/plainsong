# Index the measured layout once per PDF or Print request

The [D4 rules](../export-gates.md) give each page its own width. Print adds a
soft height based on the paper aspect. Both paths respect the 14,400 point side
limit, the raster area budget and the boundaries around wide content. The change
on December 12, 2026 keeps those rules and the public `ExportPDFPagePlanner.plan`
interface.

## Geometry

One immutable layout holds the baseline, aspect, merged spans and width index for
one measurement. The same geometry determines the first candidate, any adjustment
for whitespace, the final capture and the painted tail. Each measurement starts
fresh. A font load or a different paper size can change the answer.

- Sort text lines and atomic boxes by their top edge. Discard contained spans
  and merge overlaps greater than half a point. The remaining starts and ends
  both increase, so a binary search can find the next occupied strip.
- Overflow rectangles can nest. Sort them by top edge and store the greatest
  bottom edge of each subtree at the midpoint of its range. A width query can
  skip an entire range that begins below the page or ends above it. A tall
  parent still contributes after its shorter children end. This costs one
  additional `CGFloat` per extent. Many simultaneous overlaps still cost work
  proportional to the number of matching rectangles.
- Merge touching wide extents before snapping their edges out of occupied spans.
  Snapping can reverse nearby starts. Sort again before applying the half-point
  overlap rule. Consecutive runs share at
  most one whitespace window. Generate windows in order and advance through
  them once as page tops move down the document.

The previous planner repeatedly searched from the document start. This let
ordinary text alone produce work proportional to page count times line count.
Searching the bottom edges of the original width array would give incorrect
answers for nested rectangles. A single document-wide maximum would shrink
unrelated prose pages. Either approach would lose per-page width information.

## Safe breaks

Width can grow only to another measured width, capped at the document width
before overscan. When growth stops, check the actual capture against its hard
budget. A tall box can exceed the soft paper aspect. A box too large for its own
capture still raises `oversizeAtomicBox` or `oversizeCaptureArea`. A stale
height whose dropped-page count cannot fit in `Int` raises `geometryUnstable`.

The first span extending past a candidate break controls the gap. If it begins
at the break, there is no gap to allocate. Looking past that row to a later
one could split the row when the later one needed most of the next page.
For a genuine gap, keep D4's order of preference for assigning it above, below,
splitting, backing off and finally skipping whitespace. Truncate the preceding
page at the exact start of a relocated final row to avoid repeating ink.

The paper aspect can absorb the last half point of a page within its hard
budget. A fractional painted edge at the capture cap cannot create a separate
strip or move the last row. For a span-free document with a real overflow
above the cap, split the remaining height evenly to avoid a sliver page.

These changes cover the native planning step. WebKit still measures the DOM
and captures each page, and the joiner still verifies page counts. The
[measurements](../perf/2026-12-12-pdf-page-planning.md) distinguish those costs.
