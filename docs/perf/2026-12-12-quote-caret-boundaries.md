# Quote caret and scalar validation follow-up

- Date: 2026-12-12
- Revisions: `c7190300` → `cfa15bb` on macOS 26.6.2, Apple M4 Pro (Virtual), Xcode 26.6, Swift `-O -whole-module-optimization`.
- Procedure: run [the scalar replay](../evidence/2026-12-08-editor-scalar-boundaries/replay.sh) with Python 3.10+ as `python3`. The fixture and warm sampling method match the [original measurement](2026-12-08-editor-scalar-boundaries.md).
- Correctness: passed. Across 14,182 inputs, both revisions returned the same 9,362 replacements. Six table carets and six quote carets moved. No selection split a scalar and no quote caret crossed the edited line's start.
- Warm dispatch: the largest median increase was 61.85 ns per call (paired `(` in the middle of attributed storage, 47.20 → 109.05 ns).

## First use of a Swift string

For each trial, construct a fresh 1 MiB string with `String(repeating: "abc茶😀e\u{301}xy\n", count: 65_536)`. Without first bridging it or reading its UTF-16 length, time two consecutive `MarkdownEditing.apply(.type("(", fileKind: .markdown), to: text, selection: NSRange(location: 180_224, length: 0))` calls separately with `DispatchTime.now()`. Check that both edits exist and agree. Run baseline, candidate, candidate, baseline, discarding the first of 21 trials per process.

Across 40 trials per revision, the first call's median was 125 ns → 0.968 ms; the second was 230 ns → 542 ns. The old length shortcut could accept this offset without checking whether it split a scalar. The new check can incur linear UTF-16 indexing work on first use. This cost does not apply to the live editor's direct attributed-storage boundary check.

These diagnostic timings end at command return. They do not establish a pass or failure for the physical 16 ms keystroke-to-screen gate, which remains open.
