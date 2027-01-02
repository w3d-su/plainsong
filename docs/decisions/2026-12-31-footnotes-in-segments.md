# Documents with footnotes render in segments

## Decision

One `[^label]: text` line used to make every preview update parse the whole document. A footnote's
number depends on every call before it, and its text goes to a section at the end. Now:

- A segment renders each call with two placeholders, for its number and for the suffix of its ID.
  They are filled when the segments are joined, like heading IDs. A segment is told which labels
  the document defines, in the same way as link definitions.
- A definition at the top level gives its source lines to the renderer. The section is rendered from
  those lines and the list of calls by the same library code as in a whole render, so its numbers,
  back links and nested calls need no second implementation. It is cached until the text of a
  footnote, the calls, or the distances between the definitions change.
- The section is a last segment, so the page is patched as for any other segment. Its source lines
  are not in the order of the page, so the scroll index is rebuilt instead of patched.
- What follows a definition decides how an open code fence in it ends. An empty block of the same kind
  (a block quote or a thematic break) stands in for it. No cut is made before `[^` for the same reason,
  and none before a block quote after a list with a fence or after indented code.
- The first render guesses the labels from lines that look like definitions, so nothing renders twice.
- A definition inside a list or block quote has no lines of its own. Such a document renders whole, and
  so does one with a list-like note right after a line of text (`text`, then `[^1]: 2019. Smith`), where
  the parser reads text instead of a list.

## Why

Median time to render one edit in Node on an M1 Pro:

| Document | Edit | Before | After |
|---|---|---:|---:|
| 100 KB, 1 footnote | in the text | 46.1 ms | 0.21 ms |
| 100 KB, 60 footnotes | in the text | 52.5 ms | 0.23 ms |
| 500 KB, 200 footnotes | in the text | 244.2 ms | 0.75 ms |
| 500 KB, 200 footnotes | in the last footnote | 245.1 ms | 36.0 ms |

The first render of the 500 KB document takes 101 ms instead of 247 ms. The rest of a preview update
(DOM patch, layout, 150 ms debounce) is not in these numbers.

The last fuzzer run compared 252,000 renders with the whole-document renderer of `main` 5035b565 and
found no difference. 106,000 of them had a footnote section, and 66,000 of those were rendered in
segments. Another 272,000 renders of general documents had no difference either. An independent review
drove the page itself beside `main`'s: 44,800 renders, 1.2 million scroll targets and 81,000 checkbox
clicks without a difference.

## Alternatives considered

- Numbering the section by hand from separately rendered footnotes: it repeats the library's rules for
  back links and for calls inside footnotes.
- Rendering the document whole but only once per pause: every pause still costs the whole document.
