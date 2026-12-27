# Fence info check per keystroke after reading the whole opening marker

- Date: 2026-12-22
- Commit: working tree on `d3b03e8b`
- Environment: macOS 27.0, Swift 6.4, Apple M1 Pro, `swiftc -O`, load average 16
- Fixture: line prefixes as `linePrefixBeforeSelection` returns them, at most 64 UTF-16
  units; §12 keystroke budget 16 ms
- Procedure: a temporary program, not committed, held the old and new bodies of
  `CompletionContext.fenceInfo(in:)` with the indentation step before it. It timed 21
  interleaved pairs of 20,000 calls
- Result: at most 6.1 µs more per keystroke (median), and 0.2 µs on an ordinary
  language: pass

| Line before the caret | Before, median (range) | After, median (range) | Asks for languages |
|---|---|---|---|
| ```` ```swif ```` | 0.31 µs (0.30–0.47) | 0.50 µs (0.49–0.60) | yes, both |
| ````` ````swif ````` | 0.68 µs (0.67–0.69) | 0.90 µs (0.90–0.91) | yes, both; only the new one finds any |
| `~~~` and 61 ASCII letters | 4.59 µs (4.54–5.95) | 4.52 µs (4.47–4.82) | yes, both |
| ```` ``` ```` and 61 CJK characters | 14.93 µs (14.45–18.81) | 21.07 µs (20.56–57.50) | yes, both |
| ```` ```foo`ba ```` | 0.86 µs (0.81–1.12) | 0.64 µs (0.63–0.94) | old only |

The check runs only when the line starts with three backticks or tildes; ordinary lines
stop earlier, in `startsWithFenceMarker`, which did not change. Typing inline code that
starts a line with three backticks no longer starts a background lookup per character.
The MDX import parser also changed. It runs with the document scan after a typing pause,
not on a keystroke.

This does not measure physical key-to-screen latency. That gate stays open.
