# Documents with link definitions render in segments

## Decision

One `[label]: url` line used to make every preview update parse the whole document, because a
segment parsed alone cannot see definitions that stand elsewhere. Now `SegmentedRenderer` gives
each segment the document's definitions that it may refer to:

- Every segment reports the definitions it contains. The first one per label wins, in document
  order, also when it stands in a list or block quote.
- The parser of a segment is told which labels are defined (`remarkKnownDefinitions`). The document's
  definitions stand before the segment's own, so they win. The segment's own stay in place, because
  an MDX component with nothing but a definition in it still has a body.
- The definitions a segment may use are part of its cache key. "May use" ignores spaces and `>`,
  since a block prefix can split a label. A wrong guess costs one render, never a wrong result.
- If the definitions differ from the ones assumed, a second pass renders the segments they reach.
  Where definitions stand does not depend on what they define, so two passes always suffice.

Footnotes have [a record of their own](2026-12-31-footnotes-in-segments.md).

## Why

Median time to render one edit in Node on an M1 Pro, `Fixtures/perf-100kb.md` with one definition:

| Document | Before | After |
|---|---:|---:|
| 100 KB | 43.75 ms | 0.25 ms |
| 500 KB | 212.80 ms | 1.12 ms |

The rest of a preview update (DOM patch, layout, 150 ms debounce) is not in these numbers.
Three fuzzers compared this with the whole-document renderer of `main` 5035b565: 100,000 and 216,000
random edits of documents with definitions, and 528,000 renders of blocks typed one character at a
time. They found one difference, older than this change: `> -` after indented code was an empty list in a
segment and a dash in the whole document. No segment starts with a block quote there now.

## Alternatives considered

- Appending the definitions as text to each segment: labels with escapes would have to be written
  back exactly, and the check that a segment ends at its sentinel would no longer look at the end.
- Finding definitions with a pattern before parsing: a definition-like line inside a code fence or
  after a paragraph line is not a definition.
