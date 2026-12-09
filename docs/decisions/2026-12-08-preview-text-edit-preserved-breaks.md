# Preview text editing plans with the page's line-break setting

On 2026-12-08 the owner asked for paragraphs with soft line breaks to stay editable in the
preview when the line-break setting is `preserve` (`project-reference.md` §7.2). Before
this change every such block was read-only. The page shows a soft line break as a `<br>`,
so its own text leaves the line ending out. The planner parsed the source without the
setting, so its text kept the LF and the two never matched.

The session now passes the setting of the last patched render to the planner
(`EditScope.lineBreaks`). With `preserve`, `modelIn` cuts each text node's value at its line
endings into runs of their own, and records the place of each break in the block's own text
(`BlockTextModel.breaks`). A run never spans a break, so the caret's text node decides which
side of it typed text goes on, as at any island. Verification also requires every break to
stay where the edit leaves it. Without that check, an edit that moved or removed a line
ending would show the same own text and pass.

A render with the other setting ends the session, even when Swift names it after the chain.
The App renders the shown document again after the setting changes, and that render carries
the chain's name when its version is the chain's. Skipping the block would have left it,
and every block nested in it, showing the old setting. The block's model was also made with
that old setting.

Alternatives:

- **Split the soft breaks in the planner's parse** (`remarkLineBreaks` on the source tree).
  Its text nodes have no positions, so every split run would be read-only. Giving them
  positions would duplicate `alignRun`'s handling of dropped line prefixes.
- **Leave the blocks read-only.** This was safe but left the feature unusable for writers who
  choose `preserve`, which is the owner's call against it.
- **Have Swift send the settings render unnamed.** This also ends the session, but it puts
  page knowledge (which renders change how blocks show) in Swift. It also changes the
  protocol's meaning of a name, which other renders rely on.
- **Allow deleting a preserved break with Backspace.** A hard break cannot be deleted in the
  page either. Deleting either kind of break belongs with Return and Backspace in §2.10.
