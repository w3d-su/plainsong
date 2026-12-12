# An empty block the preview shows is an element in the page only

Markdown has no empty paragraph, so the block Return starts and the paragraph whose last
character was deleted are not in the source (`docs/preview-text-editing-design.md` §2.10).
The page must still show them, with the caret in them, until their first text writes
them, and every render in between patches the page around them.

The page puts in an element shaped as the render's would be, marked
`data-text-edit-page-only`, with a `<br>` that keeps it one line high. The mark is a
morphdom key no render has, so morphdom passes the element by when it pairs the page with
the render, and it refuses to discard it (`onBeforeNodeDiscarded`). The segment patch keeps
the page's nodes in step with its segments by count and position, so it is not used while
such an element is at the top level: the whole-root patch runs, which is what a render
that changes the blocks' number costs anyway. The session's end removes the element, and
its first text takes the mark off, after which it is an ordinary block of the source that
the render's element pairs with by position.

A split or a join is in the source at once, so it needs no mark: its new element has no
`data-line` until the render gives it one (`willPatch`), and its task box, whose toggle names
the line of the element it is in, is disabled until then.

Alternatives:

- **Take the element out before each patch and put it back after it**, beside the element
  it was next to. It needs anchors that a patch can remove or move, moving an element can
  lose the focus, and a patch failing between the two would leave the page without it.
- **Write a placeholder into the source** (an empty `<p></p>` or a non-breaking space). It
  would be in the document, in its undo stack and on disk if the session ended
  unexpectedly, for a block the writer has not typed yet.
- **Keep the empty block out of the page and show the caret in the block before.** The
  caret would not be where the next text goes, and a composition would start in the wrong
  block.
