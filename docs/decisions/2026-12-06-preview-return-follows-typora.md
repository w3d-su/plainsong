# In the preview, Return starts a new paragraph or list item and Shift-Return breaks the line

On December 6, 2026, the owner answered questions D5 and D6 of
`docs/preview-text-editing-design.md` §7 differently from the proposal. The proposal kept
the first version to text inside a block: Return ended the editing session and wrote no
line ending, and the last character of a block could not be deleted. The owner asked for
Return to make a new line and, shown the choices, chose Typora's behavior.

Return splits a paragraph at the caret into two, starts a new item in a list (leaving the
list from an empty item), and makes the text after the caret in a heading a paragraph.
Shift-Return writes a hard line break inside the block. Return in a table cell is refused
in the first version, and during a composition Return belongs to the input method.

Return at the end of a block makes an empty block, and Markdown has none. So an empty
block is in the preview only until its first character is typed, and deleting a block's
last character removes the block from the source. That reverses D5.

These are edits of structure, which the spikes did not cover. They get their own PR in the
sequence, a spike before it, and gate PT13. The design is in §2.10. Backspace at the start
of a block that is not empty, which joins two blocks in Typora, is not decided and is
refused until it is.

Alternatives: Return ends the session (the proposal: the first version would have stayed
inside what the spikes showed, but Return doing nothing is not what an editor does). Return
starts a new paragraph, with no Shift-Return (half of Typora's behavior, and a line break
inside a paragraph would have no key). Return only breaks the line inside the block (no
empty blocks needed, but no way to start a paragraph from the preview).
