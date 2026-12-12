# Source editor line spacing during viewport highlights

On 2026-12-12, compared `7df339a4` with `56af88be` on an Apple M4 Pro
(Virtual), macOS 26.6.2, Xcode 26.6. The fixture is the unframed table in
`EditorTableViewportTests`: 1,024 emoji rows between the delimiter and the
final mixed row, no trailing newline.

## Viewport regression

Run `cd Packages/EditorKit && swift test --filter EditorTableViewportTests`.
The test applies the top and tail highlights explicitly in a 420 × 320 pt
AppKit window. On the baseline the final emoji was selected at UTF-16
range {6159, 2}, but its segment ended at y=17028, above the viewport's
y=17468. The gutter drew no rows. With the configured paragraph style,
the segment occupies y=20520–20540 inside y=20220–20540. Tab and both
Shift-Tabs passed in Debug and Release.

## Typing diagnostics

A temporary Release XCTest used the same window and fixture, moved to EOF,
then inserted one ASCII `a` per iteration through the text view and coordinator.
Each iteration checked the updated model length and separately applied a fresh
highlight requested over the last 1,200 UTF-16 units. Both timers ended after
`window.displayIfNeeded()`; the second excluded parsing. Ran the built
bundles with `xcrun xctest -XCTest EditorKitTests.ViewportTimingTests` in
A B B A B A A B order, discarding 10 warmups per process. Values in ms are
the medians of the four process percentiles, 100 samples per process.

| Interval | Base p50 | Change p50 | Base p95 | Change p95 |
| --- | ---: | ---: | ---: | ---: |
| Insert through display call | 1.165 | 1.073 | 1.767 | 1.438 |
| Apply highlight through display call | 5.698 | 5.096 | 7.701 | 6.769 |

Neither interval regressed in this probe. It does not measure physical
keystroke-to-screen latency or end-to-end highlight scheduling, so it does
not certify the [16 ms and 50 ms release gates](../release-performance.md).
