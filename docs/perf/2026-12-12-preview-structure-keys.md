# Planning Return, Shift-Return and Backspace in the preview

- Date: 2026-12-12
- Commit: base `2613261` (the preview text-edit chain through #374), candidate this PR's commit.
- Environment: Apple M1 Pro, macOS 27.0, Node 24.22.1, Vitest 4.1.12 with JSDOM. The machine was busy throughout: load average 143–160 (`docs/perf` readers: the dev Mac is never idle; compare within this file only).
- Fixture: `Fixtures/large-1mb.md`, region `## Section 00400`, as in gate PT1. The budget is PT1's for a planned character, under 2 ms, applied here to each structure plan.
- Procedure: a temporary Vitest file, not committed. Each operation runs 40 times on the same model; the median and p95 are of the last 30. The section's paragraph is the block (its 40th character for a split or break, its end for Return at the end), and the first task item for an item split. The scope with neighbours is found as `SourceChain.scope` finds it, with the fixture's sections as the render's segments. Three processes ran one after another.
- Result: pass. Every plan's median is under 2 ms, and so is finding a scope, except at the edge of a segment (2.3 ms), which only a join or a removal there pays once per key.

| Operation | Median of medians (ms) | Medians, in run order |
|---|---|---|
| Return in the text (`planReturn`, split) | 0.831 | 1.212, 0.831, 0.784 |
| Return at the end (`planReturn`, with its check that a first text can follow) | 1.040 | 1.290, 0.865, 1.040 |
| First text of the empty block (`planFill`) | 0.625 | 0.894, 0.625, 0.520 |
| Shift-Return in the text (`planBreak`) | 0.681 | 0.765, 0.681, 0.545 |
| Return in a task item | 0.517 | 0.508, 0.517, 0.572 |
| Backspace at the start (`planJoin`) | 0.922 | 1.231, 0.897, 0.922 |
| Last character deleted (`planRemove`) | 1.089 | 1.089, 1.572, 0.971 |
| Scope with neighbours, in the block's segment | 0.780 | 0.769, 0.788, 0.780 |
| The same at the edge of a segment (the segment beside it is joined) | 2.344 | 2.436, 2.344, 1.969 |
| The same after a typed character the render has not shown | 1.480 | 1.480, 1.695, 1.363 |
| A block's own scope after that character (as a press in another block finds it) | 1.421 | 2.141, 1.421, 1.351 |
| Scope in the whole document (a render not cut into segments) | 1,689 | 1,749, 1,689, 1,621 |

The last row is what a scope costs when the page cannot find the block's segment. Before
this change that was every press in a block made while an edit had not been rendered yet:
the session asked for the segment of the shadow source, which is never the last render's
text then, and parsed the whole document instead. The chain now carries the last render's
segment through the edits sent since it (edits change nothing around the blocks they were
planned in, so the segment's bounds stay block bounds), which is the 1.4–1.5 ms rows. A
whole-document scope is left for documents the renderer does not cut: small ones, which
parse quickly, and ones with link definitions or footnotes, which render whole anyway.

The DOM side of a key (splitting the element, moving the caret) is not timed here; JSDOM's
numbers for it would say nothing about WebKit. Keystroke-to-screen time in the preview is
gate PT8's, not claimed. Everything here runs only while preview text editing is on, which
is a development switch, off by default; the editor's typing path is unchanged except for
the grouping flag each write carries.
