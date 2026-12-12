# Recover unique UTF-16 edits from stale editor publications

When two windows edit one document, `AppState` checks the writer and its revision before publishing. A current writer at the current revision updates the session directly. An authorized writer at an older revision needs to recover what changed between its original snapshot and each of the two new sources. Choosing the wrong occurrence of repeated text could silently apply the stale edit at another location.

The comparison uses literal UTF-16 offsets. After checking for identical sources, it trims the common prefix and suffix of each pair. A pure insertion or deletion retains every unit of the shorter input. There is a second embedding exactly when the last retained unit before the gap or the first retained unit after it occurs somewhere inside the gap. Either occurrence supplies an alternative match. Conversely, in any alternative embedding, the retained unit closest to the gap on the displaced side can move into the gap. This test needs at most two linear scans of the changed slice.

For other changes, progressively wider bands of insertion/deletion distances recover a shortest edit path. A band of width parameter `d` includes up to `d` common units on each side. Each candidate band must satisfy the same 4,000,000-cell limit as the previous proof. Band growth stops at the largest admissible parameter so rounding up to the next power of two cannot reject an otherwise admissible edit.

Two backward traversals trace the outermost shortest paths in the edit grid. At a choice, one prefers removal, match, then insertion. The other uses the reverse priority. Every optimal path lies between them. Adjacent removals and insertions can exchange order in a gap without changing the retained pairs. Coalescing these steps into source ranges and replacements discards that distinction. If both extremes retain the same pairs, the intervening paths cross the same match edges. Different retained offsets yield different edit ranges or replacement lengths and the publication is rejected.

The existing merge widens UTF-16 edits that split surrogate pairs, accepts identical edits once, and checks overlaps before applying edits from the end of the base. The budget also applies to the pure-gap shortcut, keeping acceptance at the previous threshold.

The previous implementation recovered one diff and then tracked up to two match histories per cell to prove uniqueness. Recovering the edits and checking uniqueness from the same distance grid removes the second representation. Choosing a single shortest edit script loses the occurrence check. Recording per-window edit histories would require every publisher and every session mutation to maintain a common history and define an eviction policy. The snapshot-based method keeps this work local to stale publications.

The [measurement and replay](../perf/2026-12-06-source-reconciliation.md) include ambiguous ranges, Unicode and work-budget boundaries.
