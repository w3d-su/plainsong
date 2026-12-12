# An empty block the preview shows is an element in the page only

Markdown has no empty paragraph, so the block Return starts and the paragraph whose last
character was deleted are not in the source (`docs/preview-text-editing-design.md` §2.10).
The page must still show them, with the caret in them, until their first text writes
them, and every render in between patches the page around them.

The page puts in an element shaped as the render's would be, marked
`data-text-edit-page-only`, with a `<br>` that keeps it one line high. The mark is a
morphdom key no render has, so morphdom passes the element by when it pairs the page with
the render, and it refuses to discard it (`onBeforeNodeDiscarded`), or the line ending
after it. morphdom would take that line ending as the next element's place and remove it;
once the session takes the element away, the page's blocks would then sit side by side
without one, and the next patch would replace or move the block being edited. The segment patch keeps
the page's nodes in step with its segments by count and position, so it is not used while
such an element is at the top level: the whole-root patch runs, which is what a render
that changes the blocks' number costs anyway. The session's end removes the element, and
its first text takes the mark off, after which it is an ordinary block of the source that
the render's element pairs with by position.

The empty block Return at the start of a block shows before it is the exception. A render
has the edited block where that block is, so morphdom moved the edited block back to it,
which took the caret and the focus out of it. That block never has the focus, and its place
is always before the edited block, which the patch keeps: it leaves the page for each patch
and goes back after it. For the same reason, while a block is edited, headings are paired by
place and not by their `id`, which a split or a typed character changes.

A split or a join is in the source at once, so it needs no mark: its new element has no
`data-line` until the render gives it one (`willPatch`), and its task box, whose toggle names
the line of the element it is in, is disabled until then.

Alternatives:

- **Take every such element out before each patch and put it back after it**, beside the
  element it was next to. It needs anchors that a patch can remove or move, the empty block
  being edited would lose the focus and a composition in it, and a patch failing between
  the two would leave the page without it. Only the block before the edited one is taken
  out, as its anchor is the edited block and it has no focus.
- **Write a placeholder into the source** (an empty `<p></p>` or a non-breaking space). It
  would be in the document, in its undo stack and on disk if the session ended
  unexpectedly, for a block the writer has not typed yet.
- **Keep the empty block out of the page and show the caret in the block before.** The
  caret would not be where the next text goes, and a composition would start in the wrong
  block.
