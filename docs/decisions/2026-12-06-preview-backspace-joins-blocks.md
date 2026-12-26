# In the preview, Backspace at the start of a block joins it to the block before, as in Typora

On December 6, 2026, the owner decided that Return in the preview follows Typora
(`2026-12-06-preview-return-follows-typora.md`). That left Backspace at the start of a
block that is not empty undecided, and the design refused it: a Return could be taken back
only with ⌘Z. Asked the same day, the owner chose Typora's behavior here too.

At the start of a paragraph, Backspace joins the paragraph to the one before it, so it
takes back the Return that split them. It belongs to the same PR and gate as Return
(`docs/preview-text-editing-design.md` §2.10, PT13). What Typora does at the start of a
list item and of a heading is recorded in that PR's spike before those cases are designed.

Alternatives: refuse it (the proposal: one case fewer to plan, but Return would have no key
that reverses it). Join only two paragraphs and refuse every other block (simpler, and
unlike Typora in lists, where Return is used most).
