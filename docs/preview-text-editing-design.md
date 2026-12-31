# Preview Text Editing — Design Gate

> **Status: IMPLEMENTED, OFF BY DEFAULT BEHIND A DEVELOPMENT SWITCH (2026-12-22).** Steps 1
> to 5 of §6 are in the tree: the page's side is part of the preview bundle both apps ship,
> and the Mac app writes its edits through the editor. None of it runs unless the
> development switch `Plainsong.development.previewTextEditing` is set, which has no
> Settings control. iOS never turns it on (§1).
>
> The setting is not offered to users until every gate in §5 is checked. The records there
> leave nothing open in PT1 to PT4, PT11 and PT13. PT5, PT6 and PT7 have open items. PT8 has
> measurements (`docs/perf/2026-12-15-preview-line-sync.md`,
> `docs/perf/2026-12-16-preview-editing-off.md`), taken on a busy machine and not accepted.
> PT9, PT10 and PT12 are open.
>
> The owner asked on 2026-12-06 for text in the preview pane to be editable, chose text-only
> editing and spikes before implementation
> (`docs/decisions/2026-12-06-preview-text-editing-spikes.md`), and after the spikes answered
> §7 (`docs/decisions/2026-12-06-preview-text-editing-click-undo-experimental.md`,
> `docs/decisions/2026-12-06-preview-return-follows-typora.md`,
> `docs/decisions/2026-12-06-preview-backspace-joins-blocks.md`).

## 1. Goal and non-goals

**Goal:** with the preview pane visible, the user clicks text in the preview and types. The
change is an edit of the Markdown source. It is undone from the editor's undo stack, and
the preview keeps showing what the source renders. Return starts a new paragraph or list
item and Shift-Return breaks the line, as in Typora (§2.10).

**Non-goals for the first version:**

- No formatting in the preview and no structure beyond Return: no bold or italic, no
  turning a paragraph into a heading or a list, no table rows, no editing of a link's URL.
  Those stay in the source editor.
- No editing inside code (inline or fenced), math, Mermaid, MDX placeholders, image
  alternative text, footnote references and definitions, or raw HTML.
- No change to WYSIWYG. `project-reference.md` §13 keeps it on TextKit 2 with no
  `contentEditable`, and that rule stays.
- No iOS. PreviewKit is shared, but the first version is the Mac app only.
- No second model. The source text stays the only model; the preview is never serialized
  back to Markdown.

## 2. Proposed design

### 2.1 An edit is a source range

An edit made in the preview reaches Swift as `(UTF-16 offset, length, replacement)` of the
source, planned in JavaScript from the source the preview already has. Swift applies it
through the editor, as single Replace does, so highlighting, autosave, Find, the dirty
state and undo follow the path typing takes. The preview is then rendered from the new
source as usual.

### 2.2 The editing session

One block is edited at a time: the innermost `p`, `h1`–`h6`, `li`, `td` or `th` with a
`data-line` around the caret. The block gets `contenteditable="plaintext-only"` when the
session starts and loses it when the session ends (focus leaves, Escape, another document
is shown, or a render brings a change the session did not make). The rendered HTML never
has the attribute, so the pipeline's output, the snapshot tests and `morphdom`'s input are
unchanged. Export and Print render the source in their own controller.

A block's `data-line` counts lines in the source of the last render patched, the edited
block's and those of the blocks nested in it included (§2.6). Until the
render of an edit arrives, an edit that added or removed a line ending (a soft line break
deleted) has moved the lines after it in the source the page believes, and the line a
`data-line` names there can hold another block of the same text. So the session keeps the
edits made since that render and moves the block's line through them before it looks the
block up; it does not start in a block whose line start an edit covers.

### 2.3 Mapping shown text to the source

The block's *own text* is the text of its text nodes outside islands. An island is any
element other than `em`, `strong`, `del` and `a`: code, math, footnote references, MDX
placeholders, images, the task checkbox. Nested blocks are not own text either. Blocks in
the footnotes section are not editable at all (§3), in the DOM or in the mdast.

On activation the block's source is parsed with the preview's Markdown extensions, and the
`text` nodes of the matching mdast block are collected the same way. remark-gfm's tree
transform is left out of this parse: the text nodes it makes when it links `www.x` have no
positions, and the text is the same without it. The block is editable only when the
collected values spell the own text exactly, with each line ending as LF: micromark keeps
a soft line break's CR LF or CR in the value, and parsing the preview's HTML turns both
into LF. Each character then gets the source range of its representation: one unit, two
for a backslash escape, and all of a line ending. Line prefixes that Markdown drops
(indentation, `>`, spaces before a line ending) belong to no character. A text node whose
value does not align with its source this way, all of its source accounted for, is
read-only; the rest of the block stays editable. A character reference anywhere in a text
node makes it so, also at its end, where the reference's first unit can be the character it
stands for (`a &amp;`).

With the preview's line breaks set to `preserve` (`project-reference.md` §7.2), the page
shows a soft line break as a `<br>`, which is not own text, as a hard break is not. The
block is then mapped with the page's setting (`EditScope.lineBreaks`): each line of a value
is a text run of its own, and the line ending between two runs belongs to no character. The
model keeps where in the own text each such break is (`breaks`). A run never spans one, so
an edit lands on the side of the break that the caret's text node is on (§2.4), and
verification also requires every break to stay where the edit leaves it. Spaces typed
before the line ending stay pending, and a backslash there is escaped: either would make the
break a hard one. Deleting the break itself is refused, as at a hard break. Without the setting each soft line break would be an LF in the model
and not in the page, and every block with one would be read-only.

The DOM is unchanged by this: no wrapper elements and no new attributes, which
`docs/decisions/2026-12-01-preview-markdown-dom.md` ruled out for segments for the sake of
CSS and export. The map is computed when a block is activated, so rendering does no extra
work.

### 2.4 Planning an edit

For a change of the own text from `V` to `T`, the planner tries source edits in order and
takes the first that passes verification:

1. the typed text as it is;
2. the typed text with its ASCII punctuation backslash-escaped;
3. the same, also escaping the character before it (`1.` followed by a space);
4. the same, also escaping the nearest earlier occurrence of the typed character (a
   backslash does not escape the closing backtick of a code span or the closing `$` of
   inline math, so the opening one is escaped).

**Verification** parses the edited source and accepts it only when the tree outside the
block is unchanged, the block's islands are unchanged, the block's text nodes spell `T`,
and each character is formatted as planned: the text the edit keeps stays inside the same
`em`, `strong`, `del` and `a` elements, and the typed text goes inside those of the text
node the caret was in. That is what decides the side of a formatting boundary for
punctuation, which can move as typed: a `*` typed at the end of bold `b` is
`**b\***`, since `**b***` would show it after the bold, and a `[` typed at the start of a
link's text is `[\[d](u)`, since `[[d](u)` would show it before the link. The rule is
about what the preview shows, so the inline structure may change where the text and its
formatting do not: `www.example.com` becomes a link as it is typed, which no escape
prevents in remark-gfm, so a literal autolink is not formatting here.

**Scope.** What is parsed is the block's scope, not the document: the top-level block the
edited block is in (the whole list for a list item, the whole table for a cell). When the
scope has a `[` before a `]`, a definition follows for each link and footnote identifier
the document defines elsewhere, because they decide whether a typed `[x]` or `[^x]` is a
reference. The scope is found once, when the block is activated, from the document or from
a segment of it; a segment has no definitions, since a document with any renders whole.
Where the scope starts and ends keeps its lines parsing as they do in the document, before
and after an edit:

- It starts with the top-level blocks before the edited block's back to a blank line,
  where a segment can start too. A block's first line can change the block just above it:
  it can become the title of a link definition without one, or the delimiter row of a
  table whose header row is a definition (`x|-` with the `x` deleted).
- Then the indentation of that first line, which a list's markers are measured from, and
  the line ending before it, so that nothing at the scope's start is read as the start of
  a document: a parser drops U+FEFF there, and an edit can bring one there.
- It ends after the spaces that follow its last block, not at the end of that line: in MDX
  another block can share it (`</A><B>`).

**Pending whitespace.** A space typed where Markdown drops it or where it would break a
construct (the end of a paragraph, the end of bold text, after `1.`) cannot be verified.
It stays in the DOM only and joins the next edit, so typing a space and then a letter sends
one edit of both. Deleting back to such a space removes it from the source and keeps it
pending in the DOM, and deleting it then removes it from the DOM. A change elsewhere in
the block drops it, since the caret has left it, and a change between two pending spaces
drops the one after the caret. A refused change leaves it in place.

**Refused in the first version:** a line ending in typed or pasted text (Return is §2.10),
a change that spans formatting (part of a bold word and the text after it), deleting all
the text of a formatted span (bold text of one character), a change in or across an island
or a nested block (the arrow keys can move the caret there), and anything no candidate
verifies. A refused change leaves the DOM as it was.

### 2.5 Input

`beforeinput` is cancelled for typing, deletion and plain-text paste, and the script
changes the text node itself. WebKit then registers no undo action. A composition cannot be
cancelled: WebKit applies it, and the script reads the block when `compositionend` has run,
takes the difference back out of the text node WebKit put it in, and applies it as typing
there would be. WebKit may turn a space beside the composed text into a no-break space or
back; the difference reads the two alike, and the space goes back as it was, in its own text
node. Input, a press in the block, a new composition or the end of the session
that comes before that reads it first; input is then placed in the text the read left. A
composition that changed an island or a nested block is refused, and the block it found is
put back. A session that ends during a composition drops the marked text: the input method
has not committed it, and the source does not have it. A composition that has ended is sent
even when the render that ends the session is another's: the text is committed, and only
Swift knows whether the document has changed. When just a setting did, the edit applies;
otherwise the version check (§2.7) refuses it. History input types are cancelled. Drag and
drop into the block is refused.

The page shows an accepted change in the text node of the run the source edit changed, so
that text typed where plain text meets bold text has the formatting the source gives it.

### 2.6 Renders during a session

A render must not touch the edited block: the control in §4.2 shows a render removing the
editing attribute, the marked text and the composition. The patch therefore skips the
session's block in `morphdom` (`onBeforeElUpdated`), except for what the render changed
around its text: a heading's `id`, which follows the text rendered, the targets of its
links, and the `data-line`s of the block and of the elements nested in it, paired in
document order. A bare URL or e-mail address is its own target, so an edit changes where it
leads: each link takes the target of the render's link that starts at the same place in the
block's text, and one the render has no link for loses its target. Left behind, a line
would name another block once the render's edits had moved the lines (§2.2), and the session
would write into that block. When deleting the text of a loose list item leaves its
marker, the planner takes the item's key from the source tree. The paragraph may
have started on the line after that marker. Backspace uses the same key to
locate the empty item and checks the remaining outline before removing it.

During composition the saved subtree provides the stable list of descendants.
WebKit can temporarily remove a nested list when marked text spans it. A whole
render or a changed segment updates the saved lines and any matching live subtree.
A retained suffix shifts the lines in both. If WebKit puts back the original
children with old line numbers before composition ends, the session copies the
saved lines back onto matching descendants. A mismatch restores the saved
children and rejects the composition. If composition deletes the last character,
the following input goes to the new empty block, even when the loose item's
paragraph has left the page. Input that comes after a composition in an empty block,
before the page has read it, keeps the range it names or the caret it was typed at.
A count or tag mismatch against the saved subtree, or
against the live subtree outside composition, ends the session. A change to the
outer tag also ends the session. While editing, `morphdom` matches headings by
position so a changing `id` cannot cause it to replace the active heading.

Swift names, in each `render`, the preview edit whose result its text is, when it is one.
Three cases follow from the name:

- **The chain's last edit**, with the text the page believes the source to be. It is
  patched with the block skipped. The block takes its rendered attributes before
  the patch. For a block without an ID the two elements share a key only in
  `previewNodeKey`. Replacing a whole list or table therefore leaves no temporary
  ID on a child that enters the page.
- **An earlier edit of the chain.** The page already shows more than this render, and the
  render of the last edit follows, so it is answered and not shown. Patching it would take
  a block edited since back to an earlier text until that last render arrived.
- **Any other render**, even of the same text without a name (another document, or the
  editor's change and its undo), brings a change the page did not make: the session ends
  and the render is applied in full, which also removes pending whitespace.

A render with the other line-break setting ends the session even when it is the chain's
last edit: the App renders the shown document again after the setting changes, and Swift
names that render after the chain when its version is the chain's. Skipping the block would
leave it, and the blocks nested in it, showing soft line breaks the old way, and its model
was made with the old setting.

Swift sends one render at a time and waits for `renderComplete`, so a render that is held
back must still be answered. The first version does not hold renders: with the block
skipped there is nothing to hold them for (§4.2). Holding a render until `compositionend`
is the fallback if the actual-IME gate needs it.

### 2.7 The write in Swift

A new JS→Swift message, `textEdited`, carries the edit as part of a chain: the render and
document version the chain started from, the edit's place in the chain, and the text the
range is expected to hold. A chain outlives one block's session: it lasts until a render
brings a change the preview did not make. Swift accepts an edit only for the document now
shown, when the document's version is exactly the version the previous accepted edit
produced (or the starting version for the first edit), and when the range holds the
expected text. The checkbox rule
(the latest submitted render ID) is deliberately not used: Swift submits a render about
150 ms after each edit, so the next keystroke is often planned on the render before it.
The version chain is what proves nothing else changed the source.

Swift checks the render ID before range and sequence validation. A malformed
message from an earlier document or terminated page cannot refuse a live chain.
During the write, a synchronous render after a URL change can still show the
preceding text. It carries the preceding sequence. Swift compares the exact
prefix, replacement and suffix before naming a render after this edit or
advancing the chain at the successful callback's final version. A reconciled
source that differs from the plan gets no name. If another edit from the live
page arrives inside the callback, the outer write finishes and Swift resends
the current source once to replace any optimistic text. Switching documents,
disabling editing or terminating the page retires the callback along with the
chain, even if the page has exhausted its recovery attempts.

An accepted edit goes through EditorKit's writer-authorized range write. Both
before and after writer activation the editor checks App's permission, the
installed binding, identity, editability, marked text, source, expected range
and fold visibility. Preparing or installing a document during activation
invalidates the reply before it can update the editor, even when a round trip
restores the same binding. A revision advance during activation is safe only
with the same exact source.
The preview cannot request Undo from a read-only editor, and an existing typing
run checks editability again before deleting text.

A refused edit ends the chain, also when
it is the chain's first: Swift answers with one render that is not one of the session's, the
session ends on it, and the chain's edits still on their way are dropped without another.

Switching editing off ends the page's chain immediately. Swift resets admission
to the next render ID and submits the current document once, even if the version
was already sent. This covers a rejected first keystroke and an unacknowledged
later keystroke. Further disabled messages cause no writes or renders. When
the page has outstanding edits it reapplies the source across the entire DOM,
including unchanged segments that may contain optimistic text. Re-enabling
editing starts from the new render and cannot revive a delayed old message.

### 2.8 Undo

`WKWebView` takes its undo manager from the responder chain and does not respond to
`undo:`. The preview's host view (`PreviewWebHostView`) therefore:

- supplies an undo manager nothing else uses, with registration off, so the actions
  WebKit registers for compositions are dropped and never enter the window's undo stack;
- implements `undo:` and `redo:`, with menu validation, and forwards them to the editor's
  undo manager through a closure the App supplies. It reaches the editor's stack only
  where an edit would be delivered: an editor showing the shown session, with its
  document installed and no marked text. Elsewhere the items are disabled.

An explicit-range write is one undo step and does not join a typing group (§4.3). The owner
decided (§7 D3) that a run of consecutive insertions made in the preview is one step, as
typing in the editor is. The editor therefore keeps a run: its writes register no native
undo, and the run registers one action that removes all it has typed
(`docs/decisions/2026-12-06-preview-typing-run-is-one-registered-undo.md`).

A Return, a Shift-Return or a Backspace that changes the blocks (§2.10) is one step of its
own, and must not join the run it follows: Return at the end of typed text is an
insertion at the run's end. The page therefore says, for each edit, how it joins the stack
(`undoStep`, protocol 12): `own` ends the run and is a step alone, `first` ends the run
and starts a new one that the typing after it joins (the first text of an empty block,
which writes the block), and no `undoStep` is typing
(`docs/decisions/2026-12-12-preview-structure-edits-are-own-undo-steps.md`).

### 2.9 Protocol

`PROTOCOL_VERSION` 10 (9 adds the preview's `lineBreaks` setting): `textEdited` (JS→Swift),
and `textEdit` in `render`, which names the chain and the edit whose result the text is.
11 adds `textEditing`, the switch, to `render` and `setTheme`; 12 adds `undoStep` to
`textEdited` (§2.8).
`BridgeMessage.swift` and `bridge.ts` change together (§17.5); the table is in
`project-reference.md` §7.3.

### 2.10 Return and empty blocks

Decided by the owner after the spikes (§7 D5, D6, D9). The source side is planned in
`preview-src/src/text-edit-structure.ts` and checked by the pipeline (§5, PT13 record).

A plan here changes which blocks there are, so its check is wider than §2.4's: the edited
source must parse to the blocks the plan was to make, each with the text it is to show,
the block's islands must all be there, and the rest of the scope's tree must be what it
was. A plan that fails is refused and the key does nothing.

- **Return in the middle of a block** splits it at the caret. A paragraph becomes two,
  with a blank line between and the line prefix of what it is in repeated (`>` in a block
  quote). A heading becomes a heading and a paragraph. A list item becomes two items: the
  new one has the same marker, the next number in an ordered list (the items after it are
  numbered on, as the editor's list continuation does, `project-reference.md` §6.3), and
  an unchecked box in a task list. Blanks at the cut go. Formatting the caret is inside
  ends before the cut and starts again after it (`**a b**` becomes `**a**` and `**b**`);
  at the edge of formatting the cut is outside it. Text that would start another block
  after the cut (`# `, `- `, `1. `, `> `) is escaped. New lines get the document's line
  ending. A heading ends with its line, so the text on the next line can be another block.
  It would go on with the new paragraph, so a blank line goes between them
  (`docs/decisions/2026-12-27-preview-return-separates-the-next-line.md`).
- **Return at the end of a block** writes nothing: the page gets an empty block, a
  paragraph after a paragraph or heading and an item after an item. Markdown has no empty
  paragraph. The block's first text writes it, after a heading with the same blank line
  before text on the next line.
- **Return in an empty item at the end of its list** leaves the list: the empty item
  becomes an empty paragraph after the list. Text on the line after the list is kept out
  of it by a blank line too.
- **Return at the start of a block** writes nothing either, as in Typora: the page gets an
  empty block before it, a paragraph before a paragraph or heading and an item before an
  item, and the caret stays at the start of the block's text. The empty block is in the
  page only and not the one the caret is in; its first text writes it, and the items
  after a new one are numbered on. A heading may follow a paragraph's line with no blank
  line between, which would take in the new paragraph, so a blank line goes before it
  there (the scope runs back to a blank line and has that line).
- **Shift-Return** writes a hard line break: a backslash before the line ending, which
  stays visible in the source where two trailing spaces would not, then the line prefix.
  At the end of a block a break has nothing to come before, so it waits in the page and
  is written with the text typed after it.
- **Backspace at the start of a paragraph** joins it to the paragraph or heading before
  it, which is the inverse of Return.
- **A block left without text.** A paragraph goes from the source, with the blank line
  before it, and stays in the page while the caret is in it; its next text writes it
  back. The only paragraph of a document or of a block quote does the same, and the line
  endings and the `>` around it stay in the source. A heading or a list item keeps its marker in the source (`## `, `- `), as in
  Typora, and Backspace in it then removes the marker too. Where the marker cannot stay
  without text (the box of a task item is text unless something follows it) the item goes
  whole and is written back with its marker. Only a block whose text in the source is the
  text the page showed goes: the source may have more there than the page.
- **During a composition** Return belongs to the input method and never splits.

**The page's side** (`text-edit-structure-keys.ts`, `text-edit-structure-dom.ts`). The keys
are read on `keydown`, which is cancelled, so WebKit inserts nothing; a key with ⌘ or ⌃,
and any key in a composition, is left alone. `insertParagraph` and `insertLineBreak` that
come without a key are Return and Shift-Return. A Return that comes after a composition
has ended and before it was read only reads it. The page shows a plan at once, in elements
shaped as the render of it will be, so the patch that follows finds them in place:

- A split moves what follows the caret into a new element after the block, with the
  formatting it is in, and the caret goes there. A new item copies the item's element; its
  task box is unchecked and disabled until a render gives the item its line, as a toggle
  names the line of the element it is in.
- An empty block is an element in the page only, marked `data-text-edit-page-only`, with a
  `<br>` that keeps it one line high. morphdom keys it, so the patch passes it by, and
  leaves it in place (`onBeforeNodeDiscarded`), with the line ending after it: without that
  the page's elements and the next render's stop pairing by place once the block goes, and
  the patch replaces or moves the one being edited. The segment patch is not used while one
  is a top-level element. Its first text, typed or composed, writes it and takes the mark off.
  The session's end takes it away. The empty block Return at the start of a block shows
  before it is the block's until the caret leaves; a press in it puts the caret there. It
  leaves the page for each patch and goes back before the block after it: morphdom would
  otherwise move the edited block, which the render has where the empty block is, and the
  caret and the focus with it.
- While a block is edited, headings are paired with the render's by their place, not by
  their `id`: a split or a typed character changes a heading's `id`, and morphdom takes
  the elements after a heading whose key changed out of their places.
- A block whose last character was deleted stays where it was, empty: in the page only when
  its source went, or the render's own empty element when its marker stayed.
- A Shift-Return that waits is a pair of `<br>` in the page only; Backspace drops it, and
  any other change than typing at it drops it first.
- A join and a removal need the blocks beside the edited one. Their scope is found in the
  block's segment of the last render, carried through the chain's edits since then, with
  the segment beside it when a neighbour is there, and in the whole document when the
  render was not cut into segments or an edit since reached a segment's bound. Text written
  at a bound is the next segment's.
- A press in a block before its render finds the block's line through the edits since the
  render; a block written before it, on its line, moves it to a later line.

Not in this version: Backspace after a hard break deletes nothing (a deletion across an
island is refused, §2.4; ⌘Z undoes a Shift-Return), and a heading or item left empty in the
source cannot get the caret back once it has left it (a block without text does not start
a session). Nor can a document or a block quote whose only paragraph was deleted: Backspace
in the empty paragraph takes it from the page and leaves the quote's `>` in the source.

Refused in the first version, so the key does nothing:

- Return and Shift-Return in a table cell; Shift-Return in a heading.
- Return in a list item that has more than one paragraph or a list inside it, in a
  heading with a closing sequence of `#`, and in a setext heading.
- Backspace at the start of a heading or a list item. In Typora it changes what the
  block is. Typora's exact behavior there has to be recorded from the app before this is
  designed; it could not be driven from the shell this was written in.
- Backspace at the start of a paragraph whose block before is not a paragraph or a
  heading, and of a paragraph with soft-wrapped lines before a heading.
- Any plan that would change what is around the block: removing the paragraph between
  two lists would make one list of them.

## 3. Scope of the first version

| Construct | In the preview |
|---|---|
| Paragraph, heading, list item, table cell, block quote paragraph | Text is editable |
| Text inside bold, italic, strikethrough, link | Editable; the markers and the URL are not |
| Task list item | Text is editable; the checkbox toggles as today |
| Paragraph in an MDX flow component | Editable |
| Inline code, fenced code, math, Mermaid | Read-only |
| MDX placeholders, lowercase HTML elements with inline content | Read-only |
| Footnote references and definitions, images, raw HTML | Read-only |
| Text with a character reference (`&amp;`) | That text node is read-only |
| Reference links and blocks whose text does not match the source | Read-only block |
| Return, Shift-Return | New paragraph or list item; hard line break (§2.10). Refused in a table cell |
| Deleting a block's last character | Removes the paragraph; a heading or list item keeps its marker (§2.10) |

## 4. Spike results — 2026-12-06

Run on macOS 27.0 (26A428), WebKit 22625.1.29.11.27, Apple M1 Pro, Xcode 27.0, Node 24.22.

**Recommendation: GO for a production PR sequence behind an off-by-default setting**, on
the conditions in §5. The three risks have a workable answer in the prototypes. The
evidence is automated; none of it is an input method's own event stream, a key press, or
a pointer.

### 4.1 Spike C — mapping and planning: PASS

The prototype was `preview-src/src/text-edit-spike.ts` and `text-edit-spike-dom.ts` (§2.3,
§2.4) with tests in `preview-src/test/text-edit-spike.test.ts`, at the spike's revision
(#348). The planner PR turned them into `text-edit-plan.ts`, `text-edit-source.ts` and
`text-edit-dom.ts` (§5, PT1 record). The oracle is the shipped pipeline: every accepted
plan is rendered again from the edited source, the edited block must show exactly the
planned text, and every other block must show what it did.

- **Coverage.** In 14 fixtures, 675 of 676 blocks with own text get a model, and every
  character of the modelled blocks maps to a source range (snapshot beside the test). The
  one block without a model is the
  paragraph inside a lowercase `<div>` in `kitchen-sink.mdx`.
- **Round trip.** A sweep of 60 positions in each of 12 fixtures, 17 insertions and a
  deletion at each, planned 12,919 changes: 12,832 edits, all of which rendered as
  planned; 85 pending whitespace; 2 refused, both the last character of a text node. The
  committed test runs 6 positions per fixture.
- **Escapes.** Typed `*`, `` ` ``, `$`, `|`, `[`, `<`, `{` and `1.` are written so that the
  preview shows them as typed. CJK and astral characters keep UTF-16 offsets exact.
- **Cost.** The prototype parses the whole document for each candidate: a median of 68 ms
  to plan one character in `perf-100kb.md` (Node, jsdom). Planning the same change with a
  paragraph as the whole document took 0.24 ms. Production must verify within the block's
  segment (PT1).

Rerun at the spike's revision: `cd preview-src && npx vitest run
test/text-edit-spike.test.ts`. The sweep:
`PLAINSONG_TEXT_EDIT_SPIKE_SAMPLES=60 PLAINSONG_TEXT_EDIT_SPIKE_REPORT=/tmp/report.json`
before the same command.

### 4.2 Spike A — marked text: CONDITIONAL PASS

`Packages/PreviewKit/Tests/PreviewKitTests/PreviewTextEditSpikeTests.swift` loads the
shipped bundle in a `WKWebView` in a window, injects a prototype editing layer
(`PreviewTextEditSpikeSupport.swift`), and drives `setMarkedText` (`ㄊ` → `ㄊㄞ` → `ㄊㄞˊ`)
and `insertText` (`臺`) through the web view's `NSTextInputClient`.

- **Control.** A render that patches the edited block during a composition ends it:
  `compositionend` arrives with empty data, the marked text is gone, and `morphdom`
  removes the editing attribute.
- **Changes outside the block.** With other nodes rewritten, inserted before the block and
  removed, and attributes changed on the block and the root, the composition continued and
  committed. A patch that skips the edited block is therefore enough.
- **Held render.** A render held during the composition and answered when it ended left the
  composition intact. Swift sends one render at a time (`PreviewRenderDispatch`), so the
  render of the edit arrived only after the held one was answered.
- **The edit.** After `compositionend` the block's text differed from its text at
  `compositionstart` by the committed character. The range was correct after CJK and
  astral characters, and Swift applied it as an `NSString` range. When the render of the
  edited source had been answered without a patch, the caret was still after the
  character and the next typed character was recorded at the next offset.
- **Events WebKit sent:** `compositionstart`, then for each step `compositionupdate` and
  `beforeinput`/`input` of `insertCompositionText` (not cancelable); at the commit
  `deleteCompositionText` (not cancelable), `insertFromComposition` (cancelable), then
  `compositionend`.

Conditional because the marked text came from `NSTextInputClient` calls, not from the
Zhuyin input method, and because the test stands in for the production patch: it answers a
render of the session's source without patching instead of patching around the block.

### 4.3 Spike B — undo: PASS, with one decision for the owner (since made, §7 D3)

Same PreviewKit test file, and
`Packages/EditorKit/Tests/EditorKitTests/PreviewTextEditUndoSpikeTests.swift`.

- Input the script cancels and applies itself leaves `canUndo` false. A composition commit
  registers "Undo Typing" with `webView.undoManager`, which is the window's: `WKWebView`
  has none of its own. Cancelling `insertFromComposition` and inserting the text by script
  does not prevent that.
- A view above the web view that overrides `undoManager` receives WebKit's registrations,
  and the window's manager stays empty.
- The responder chain from the focused web view is `WKWebView` → `PreviewWebHostView` →
  content view → `NSWindow`. Only the window responds to `undo:`, and it does not use the
  manager the host supplied. A host view that implements `undo:` receives the action.
- WebKit's own undo rewrites the DOM and reports `historyUndo`, so it must never run: the
  source would not change with it.
- In the editor, `insertText(_:replacementRange:)` on a text view that is not first
  responder publishes each write as one revision, leaves the editor's caret and focus where
  they were, and undoes and redoes exactly, with CJK and astral characters before the
  range. Three consecutive one-character writes are three undo steps; inside one undo
  group they are one. `EditorReplaceExecutorTests` and `EditorReplaceWriteOutcomeTests`
  already cover the authorized write: one undo step, earlier typing kept as its own step,
  and no step left by a stale preflight or a rejected publication.

Rerun: `swift build --build-tests && swift test --skip-build --filter
PreviewTextEditSpikeTests` in `Packages/PreviewKit`, and the same with
`PreviewTextEditUndoSpikeTests` in `Packages/EditorKit`. The PreviewKit tests show a window
without activating the app.

### 4.4 Not shown by the spikes

- macOS 14, the deployment target. The WebKit and editor tests passed on macOS 27.0
  locally and on the `macos-15-arm64` runner in the CI run of #348.
- The Zhuyin input method's event stream, its candidate window position, and any other
  input source. Pinyin is not tested (`decisions/2026-11-17-zhuyin-only-ime-testing.md`).
- Real key presses: ⌘Z and ⇧⌘Z reaching the host view rather than being consumed by
  WebKit, arrow keys, Home and End, Escape.
- The pointer: placing the caret by click, selecting, double and triple click, clicking a
  link or a checkbox inside editable text.
- The production patch that skips the edited block, and the Swift version chain. Both are
  designs here.
- How pending whitespace looks. A trailing space collapses in HTML, so the DOM probably
  needs a no-break space while it is pending.
- Autocorrect, text replacement, dictation, the emoji picker, spelling suggestions, paste.
- Scroll sync while typing in the preview, VoiceOver, typing latency in WebKit, and the
  editor's typing latency with the feature present.

## 5. Production gates

A production PR checks the gates it claims. All must be checked before the setting is
offered to users.

| Gate | Passes when |
|---|---|
| PT1 Planner | The planner has the Spike C oracle as a test; it verifies within the block's segment and agrees with whole-document verification on the sweep; planning one character takes under 2 ms in `large-1mb.md`; once the page imports it, the bundle stays under its budget |
| PT2 Protocol and fence | Protocol 10 on both sides; ten edits sent before the first render are all applied in order; an edit after a change from the editor, a document switch or an external reload is refused and the session ends; a refused edit leaves no undo step |
| PT3 Editor write | Edits go through the writer-authorized range write; marked text in the editor, a failed preflight and a rejected publication refuse; undo grouping follows D3 |
| PT4 Input method | An opt-in actual-Zhuyin harness for the preview (as `WYSIWYGActualIMEEventGateTests`) passes at the start, middle and end of a block, beside formatting, and with a render arriving mid-composition; Return during a composition commits it and writes no line ending; the owner signs off on a real Mac, including the candidate window's position |
| PT5 Undo and redo | ⌘Z and ⇧⌘Z with the caret in the preview undo and redo source edits from either pane; the Edit menu items are enabled and titled from the editor's stack; WebKit's undo never runs |
| PT6 Render guard | The edited block is never patched during a session and the rest is; the session ends on focus loss, Escape, a document switch and a foreign render; no editing attribute outlives a session; Mermaid, math and highlighted code elsewhere are patched as today |
| PT7 Scroll sync | Typing in the preview does not scroll either pane; D4 decides whether the editor follows |
| PT8 Latency | The editor's typing gates are unchanged with the feature on and idle; a new `docs/perf/` file records preview keystroke-to-DOM time and the editor's typing latency during preview typing (§12, §17.8) |
| PT9 Pointer and selection | Click places the caret; selecting and copying preview text work as today; links and checkboxes follow D2; pending whitespace is visible |
| PT10 Accessibility | VoiceOver reads the edited block as editable text and announces changes |
| PT11 Safety | Only text nodes are written, never HTML; paste takes `text/plain`; drops are refused; the CSP and the remote-image rules are unchanged |
| PT12 Documents | `project-reference.md` §7 and its protocol table, both READMEs, a decision file for the release level |
| PT13 Return and empty blocks | A spike first shows every case of §2.10 rendering as planned through the pipeline oracle; then Return, Shift-Return, Backspace at the start of a block, the empty block and deleting a block's last character behave as §2.10 says in paragraphs, headings, block quotes and tight and loose lists; each is one undo step |

### PT1 record — 2026-12-06

The planner is `preview-src/src/text-edit-plan.ts` (models and plans),
`text-edit-source.ts` (parsing and the scope) and `text-edit-dom.ts` (the preview's side),
with `test/text-edit-plan.test.ts`. The page does not import it, so the bundle is unchanged
and the bundle clause of PT1 stays open until it does.

- **Oracle.** The Spike C oracle is the test's: every accepted plan is rendered by the
  shipped pipeline. The fixture counts are those of §4.1.
- **Scope against the whole document.** Each plan in the tests is also made with the whole
  document as the scope and must decide the same edit. The sweep of §4.1, run again with
  the planner, planned the same 12,919 changes with the same outcomes (12,832 edits, 85
  pending, 2 refused), each decided as the whole document decides it and each edit
  rendered as planned. Definitions and footnotes have their own cases: with a definition
  elsewhere (also one inside a block quote, or with an escaped bracket in its label) a
  typed `[ref]` is escaped, and without one it is written as typed.
- **Where a scope first parsed differently.** Two reviews of the planner PR found scopes
  that the document parses differently; each now has a test that plans it both ways and
  renders it, and the scope's start and end are as §2.4 now says. A block directly under
  another one: under a link definition without a title a typed closing `"` made the
  paragraph that definition's title, and the preview showed nothing; under one with a
  title, deleting the `x` of `x|-` made the definition a table header; under indented
  code, `2)` was escaped though it starts no list there. Also CR-only line endings (the
  scope was the whole document and could name the wrong paragraph); a definition whose
  label normalizing changed (`[ ^a]` was written as a footnote label, `[a\ ]` as one whose
  bracket is escaped); two MDX flow tags on one line; and U+FEFF at the start of a line or
  of the document, or typed there. Blocks in footnote definitions had models; they are
  now read-only, as §3 says.
- **What a third review found.** Punctuation typed at a formatting boundary could land on
  the other side of it (`**b***` for a `*` typed inside the bold), since verification
  compared the text and not its formatting; it now compares both (§2.4). A soft line break
  in a CR LF or CR document made the block read-only, since its value kept the CR that the
  page shows as LF. A text node ending with a character reference whose first unit is the
  character it stands for was taken as aligned. Each has a test. The sweep, run again,
  planned the same 12,919 changes with the same outcomes. Comparing the formatting adds
  about 0.02 ms to planning a typed character in `large-1mb.md`: medians of 0.22 to 0.23
  ms before and 0.25 ms after, the two planners alternating in one process, 700 plans each,
  at a load average of about 70.
- **Time.** Planning a typed character in a paragraph of `large-1mb.md`, with one section
  of the fixture as the region: a median of 0.36 to 0.46 ms in three runs of that test
  alone, and 0.24 to 0.28 ms when the rest of the file had run first (Node 24.22, JSDOM,
  Apple M1 Pro), against the 2 ms of PT1. This is not a WebKit number; PT8 has that. The
  test fails on the median only off CI.
- **Definitions.** A document with definitions renders whole, so its scopes carry them.
  With 500 definitions elsewhere, a typed character in a paragraph without a `[` before a
  `]` plans in 0.16 to 0.24 ms: its scope is parsed without them. In a paragraph with a
  link, every candidate still parses all 500: 20 to 36 ms at a load average of 30 to 50,
  and the same as before this rule in a run that alternated the two. That case is
  outside PT1's measure; only identifiers the scope could name would make it cheaper.

Rerun: `cd preview-src && npx vitest run test/text-edit-plan.test.ts`. The sweep:
`PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES=60 PLAINSONG_TEXT_EDIT_SWEEP_REPORT=/tmp/report.json`
before the same command.

### PT2 and PT3 record — 2026-12-06

Protocol 10, the chain, and the editor's write are in place. No page sends `textEdited`, so
the tests hand it to the controller as the bridge would, and the preview's behavior is
unchanged.

- **PT2.** `PreviewTextEditChain` and `PreviewController+TextEdits.swift`, tested in
  `PreviewTextEditTests`: ten edits sent before any render of them are applied in order; a
  render of a version the chain made carries that edit's name; an edit after another
  change, out of order, or refused by the App is refused, the chain ends, and the
  document is rendered again without a name, once per chain; a first edit from that render
  starts a new chain. An edit from a document shown earlier is refused without a render:
  the shown document's own render already replaced it. What PT2 says about the session
  ending is the preview's side and belongs to the session's PR.
- **PT3.** `EditorSourceEditDispatcher` and `performSourceEdit`, tested in
  `EditorSourceEditExecutorTests`: the write is the writer-authorized range write a single
  Replace takes; a stale revision or identity, a range that does not hold the expected
  UTF-16 units, marked text in the editor, App's refusal, a failed preflight and a
  rejected publication all refuse, and a rejected publication leaves no undo step. Undo
  follows D3: a typed run is one step, including deleting back into it and the planner's
  escapes, and any other change ends the run.
- **In the App.** `AppState.applyPreviewTextEdit` gives the edit the commit decision a
  Replace gets and sends it to the editor in the preview's window.
  `AppTests/PreviewTextEditHostedTests.swift` drives the production window: ten
  keystrokes are one undo step of the editor, the undo ends their chain, a range that does
  not hold the expected text is refused, and an edit does not reach the next document
  shown. These two tests have not run on the development Mac, whose disk was too full for
  an app build; CI runs them, with the rest of the hosted suite.

### PT6 and PT11 record — 2026-12-06

The session is in the page (`preview-src/src/text-edit-session.ts`), off unless the App
turns it on. Protocol 11 adds `textEditing` to `render` and `setTheme`; the App sets it
from the development switch `Plainsong.development.previewTextEditing`, which has no
Settings control. With the switch off the page behaves as before.

- **PT6.** `text-edit-guard.ts` names the edited block and the patch skips it. In
  `test/text-edit-session.test.ts` (the events WebKit sends, in JSDOM) and
  `PreviewTextEditSessionHostedTests` (typing and composing through the web view's
  `NSTextInputClient` into the shipped page): a render of the chain's own edits leaves the
  block, its text node and the caret alone while the chain goes on; any other render ends
  the session and is shown in full; the session also ends on Escape, when the focus leaves
  the block, when another block is pressed, and when the switch goes off; no editing
  attribute outlives it. Still open in PT6: Mermaid, math and highlighted code elsewhere
  during a session have no test of their own, and a document switch is covered only as
  "any other render".
- **PT11.** Only `Text.replaceData` writes to the page, and only inside the edited block.
  Typing, deletion and paste are cancelled and applied by the script; paste takes the
  event's plain text and puts lines on one line; a drop, Return, formatting and history
  input are cancelled and do nothing. The CSP and the remote-image rules are untouched.
- **A render from inside the write.** The hosted fixture renders as soon as it applies an
  edit, before the controller sees the write return. Such a render now records the edit
  and carries its name; before, it ended the session after every keystroke.

Not in this PR: the actual-Zhuyin harness (PT4), which is the next one. The marked text in
the hosted test comes from `NSTextInputClient` calls, as in the spike.

### PT5 and PT7 record — 2026-12-06

- **PT5.** While text editing is on, `PreviewWebHostView` returns an undo manager of its
  own from `undoManager`, with registration off, so what WebKit registers for a
  composition is dropped, and it implements `undo:`, `redo:` and their validation,
  sending them to the editor's undo manager
  (`EditorSourceEditDispatcher.undoManager(ofEditorIn:installations:)`, nil where `send`
  would not deliver). With editing off the view takes no part.
  `PreviewTextEditUndoRoutingTests` sends the actions from the focused web view through
  the responder chain, and covers the dropped registrations, a group WebKit opens, and
  undo with no editor's stack (disabled; the window's stack is not used). The hosted App
  tests do the same in the production window: a typed run is undone and redone as one
  step with the menu items titled from the editor's stack, and an edit typed in the
  editor is undone from the focused preview.
  Open in PT5: a real ⌘Z key press (WebKit sees the key before the menu does), and what
  the page does after the undo. The render of an undo is not one of the chain's, so the
  editing session ends and the caret has to be placed again.
- **PT7.** The preview takes the scroll owner token before each of its edits is written
  (`EditorPreviewScrollCoordinator.previewWillEditText`), so a viewport change the write
  causes in the editor is not sent back to the preview; whether the editor follows is
  D4: it does not. `EditorPreviewScrollCoordinatorTests` covers the claim and its decay.
  Open in PT7: a hosted test that the write of an off-screen edit moves neither pane, a
  viewport change the editor reports after the 100 ms decay, and whether an undo asked
  for in the preview takes the token too (it does not yet: a viewport change the undo
  causes in the editor is sent to the preview as any other is).

### PT6 addition — 2026-12-06 (pairing the block, and renders the page is ahead of)

Two faults of the session as first merged into its branch (#352), found while designing
Return:

- **Typing in a heading ended the session.** `morphdom` pairs elements by `id`, and the
  heading's slug changed with its text, so the render of the edit replaced the heading the
  caret was in. The block and its rendered element now share an `id` for the patch.
  `test/text-edit-session.test.ts` covers the whole-document patch and the segment patch;
  `PreviewTextEditSessionHostedTests` types in a heading in WebKit.
- **A render of an earlier edit was patched.** With the caret moved to another block, it
  took the first block back to an earlier text for a moment. Such a render is now answered
  with `renderComplete` and not run through the pipeline at all, which also saves a render
  for each keystroke typed faster than Swift renders.

The segment patch (a document of several segments) had no test with a session before; it
has one now.

### PT13 record, part 1 — 2026-12-06 (the plans; the page does not use them yet)

`text-edit-structure.ts` plans the source edits of §2.10 and `text-edit-blocks.ts` has
what they need to know about the source (units, line prefixes, cuts, markers). The page
does not import them. This is the spike PT13 asks for, kept as the module and its tests,
as the planner of PT1 was.

- **Cases.** `test/text-edit-structure.test.ts` has each case of §2.10 with the source it
  must produce: splits of paragraphs, headings and items (tight, loose, ordered, task,
  nested, in a block quote, soft-wrapped), formatting ended and started again, escapes
  after the cut, CRLF, MDX, the first text of an empty block, leaving a list, the hard
  break, the join, and a block left without text. Every accepted plan is rendered by the
  shipped pipeline, which must show the planned blocks.
- **Sweep.** `test/text-edit-structure-sweep.test.ts` plans every operation at sampled
  blocks and carets of 12 fixtures and renders each accepted plan: the blocks it was to
  change must show what was planned and every other block what it showed before. With
  250 samples of each fixture: 2,243 splits, 2,678 first texts of an empty block (after
  the block or before it), 3,190 line breaks, 616 joins, 2,441 removals each written back
  again, and 1,072 dropped markers, all as planned. The committed run samples 5.
- **Refusals in the sweep** are those of §2.10 and no others were found: 2,541 breaks in
  headings and table cells, 1,056 Returns in blocks that are not split, 1,934 joins of
  what is not a paragraph. 43 breaks found no edit: the caret was at the start of the
  block, or inside a bare URL. The 120 Returns at the start of a block that found no edit
  in the first run make an empty block before it since 2026-12-08, and are among the
  first texts.

Rerun the sweep: `PLAINSONG_TEXT_EDIT_SWEEP_SAMPLES=250 npx vitest run
test/text-edit-structure-sweep.test.ts --reporter=verbose`.

Not done here: the page's side of all of it (the keys, the empty block in the page, the
caret), which is the next PR, and each edit being one undo step.

### PT4 record — 2026-12-06 (the harness), passed 2026-12-12

`PreviewTextEditActualIMETests` is the opt-in harness: it selects the enabled Zhuyin input
source, types `w 9 6` (ㄊㄞˊ) and commits with space and Return, by key events posted to
the test process, as `WYSIWYGActualIMEEventGateTests` does for the editor. It runs five
caret positions (the end, the start and the middle of a block, the end of bold text, just
after bold text). In each it first types `x` elsewhere in the block and holds back the
render of that edit until the composition is under way, so that a render of the page's own
edit arrives in the middle of it. It requires that no source edit is made while text is
marked, that the commit is exactly one edit of one character with no line ending, and that
the block is still the one being edited.

**Only the owner runs it.** The shell this was written in has no Accessibility event-posting
access, and asking for it opens a system prompt, so only the skip path is tested. The
owner runs it:

    cd Packages/PreviewKit
    PLAINSONG_RUN_ACTUAL_IME=1 swift test --filter PreviewTextEditActualIMETests

It takes the keyboard focus for about half a minute. A first run is expected to need
adjusting: where WebKit puts the caret beside formatting, and how many keys the candidate
window takes, are known only from a run. The candidate window's position is checked by eye.

Found while writing it: between the end of a composition and the reading of its result,
input that is not part of a composition (a Return, a key) was let through to WebKit. It
is not now: such input reads the ended composition first, and is then handled as at any
other time.

**First run — 2026-12-12: failed in all five scenarios.** The owner ran it on a real Mac.
What it showed, and what changed:

- *The page.* After bold text, the source written looked right but did not match: the space
  after the composed character was, almost certainly, a no-break space. WebKit rebalances the
  whitespace beside text it composes, and the page took the changed space for part of the
  composition, writing `台` and a no-break space over the space; at the end of bold text that
  edit lay outside the bold text. A composition's change is now read with a space and a
  no-break space alike, and the spaces WebKit changed go back in the text nodes they are in
  (`composedChange`, `restoreSpaces` in `text-edit-view.ts`).
- *The harness's timing.* In every scenario the marked text reached the page only after the
  next key, and the harness, reading the page 0.4 s after the third key, found no
  composition. It now waits for each key's update, pumping events meanwhile.
- *The harness's input.* Each scenario had its own window and web view. In the second, the
  input method took the first key as a full-width `ｗ`; in the third, as `ㄊ` typed without
  marked text, which the page wrote as typing. One window and web view now serve every
  scenario, as in the editor's harness, and a first key that is not `ㄊ` fails the scenario
  as the harness's input.
- *The commit.* Space and Return are pressed one at a time until the composition ends, since
  a Return after that splits the block (PT13).
- *The render in the middle* (found in review). It was a render of the version already
  shown, which the controller does not send again, so none arrived during a composition. It
  is now the held render of the typed `x`; a run without keys shows the page keeps the
  session, the focus and the caret through it.

The harness prints the composition, key and input events, the edits and the source, with
no-break spaces and other invisible characters spelled out.

**Second and third runs — 2026-12-12, on `1ca675cd`: passed in all five scenarios, both
times with the same output.** In each, the edits are the typed `x` and one `台`, and the
source holds no no-break space.

- *Marked text.* The marked text went `ㄊ`, `ㄊㄞ`, `台`, and it never reached the source.
- *The held render.* It arrived after the second key and left the composition alone.
- *The commit.* It took space (the candidate window), Return (the choice) and a second Return.
  That last Return's `keydown` reaches the page after `compositionend` and is not marked as
  composing; the page writes no line ending for it.
- *Just after bold text.* WebKit put the character in the bold text (`**bold台**`), one of
  the two sides the scenario allows.

*The candidate window.* The owner saw it above the text, covering about half of it.
WebKit's rect for the marked text is right: measured from the page (`markedRange`, then
`firstRectForCharacterRange` through WKWebView's asynchronous text input calls), it is within
a point of where `ㄊㄞ` is drawn. The harness window was at the bottom left of the screen.
The text sat about 300 points above the Dock, and the input method seems to have moved its
window up into the text for want of room below. The window is now high on the screen. The harness
records where WebKit puts the marked text at the space, along with every window that opened or
moved since the composition began, of any process but the stage's own window. It fails if one
of them covers the text, and when it finds none it says so: the window is then checked by eye only.

A fourth run (`efb20d60`) passed again. It looked only at windows of other processes that opened
at the space, found none, and so checked nothing; the measurement above replaces it.

**Owner sign-off — 2026-12-12: PT4 passes.** In the fourth run the owner saw the candidate
window below the text, not covering it, which is where TextEdit puts it for the same input.
The input method chooses that place from the rect WebKit gives, and the page gives the right
one; it does not choose the side.

### PT13 record, part 2 — 2026-12-12 (the page's side)

The page uses the plans of part 1 (`text-edit-structure-keys.ts`, `text-edit-structure-dom.ts`,
`text-edit-chain.ts`), and each structure edit is one undo step (protocol 12, §2.8).

- **Cases.** `test/text-edit-session-structure.test.ts` runs §2.10 in the page: splits of a
  paragraph, a heading, and tight, loose, ordered and task items; Return at the end and
  its empty block written by typing and by a composition; leaving a list; Return at the
  start and a press in its empty block; Shift-Return in the text, at the end with typing
  and with a composition, and dropped with Backspace; the join and its refusals; a
  paragraph and a heading left without text, written back and dropped; renders arriving
  while an empty block is in the page, at the top level and in a list; keys in a
  composition and with ⌘; a table cell; and the undo step of every edit.
  `test/text-edit-session-structure-render.test.ts` has the renders that follow: with the
  empty block before the block edited (a paragraph, an item, a line break in it), after a
  heading's split and while an empty block follows a heading whose `id` changed, with the
  caret still in the block; in the block after an empty block that a render passed by,
  once the session has left it; Return and Shift-Return after the caret left a waiting break;
  and a press in a block after a block was written before it, in a paragraph, a block
  quote and the document's start. `test/text-edit-chain.test.ts` has the scope with
  neighbours across segments and edits, and edits at a segment's bound.
- **WebKit.** `PreviewTextEditStructureHostedTests` sends the web view key events (Return,
  Shift-Return, Backspace) in a real `WKWebView` with the shipped bundle: the source edits,
  their undo steps, the renders that follow, the block still being edited, and the caret.
- **Undo.** `EditorSourceEditUndoGroupingTests` shows an `own` edit after a typing run as a
  step of its own, and a `first` edit joined by the typing after it.
- **Time.** `docs/perf/2026-12-12-preview-structure-keys.md`: each plan takes about 1 ms
  in `large-1mb.md`, and finding the scope with neighbours about 1–2.5 ms.

The gate also asks for block quotes, which the planner's cases cover (part 1); the page
does nothing different in them. Nothing that §2.10 asks is open. PT4's Return during an
actual Zhuyin composition passed in the harness (PT4 record): the Return that commits writes
no line ending.

### PT10 baseline — 2026-12-12 (before any accessibility work)

This is a probe, not a gate check, and it is not committed. The shipped page ran in a hosted
window. A separate process read it through the accessibility API, as VoiceOver does. (Read
from the test process itself, AppKit answers on the calling thread, which is not the main one.)

- *Editable text: met by WebKit as it is.* The edited block is the focused element. Its role
  is `AXTextArea` ("text entry area"), its value is the block's text and can be set, and its
  selected range is the caret.
- *Changes: probably not met.* VoiceOver speaks typed and deleted text from the information
  that comes with `AXValueChanged`: `AXTextStateChangeType` edit, and `AXTextChangeValues`
  with the text and `AXTextEditType` typing. WebKit's own typing posts it, as
  `execCommand("insertText")` in a plain `contenteditable` page showed. The page cancels
  `beforeinput` and writes text nodes itself, so its changes post `AXValueChanged` with no
  information, as a script's write in the plain page does. WebKit writes marked text, so that
  carries the information. The commit, which the page writes again, does not. Step 6 has to
  supply what typing, deletion and commits would have told VoiceOver.
- *Not read.* Deletion was not read: a synthetic `deleteContentBackward` has no target range,
  so the page deleted nothing. Return was not read either.

The owner's listening check with VoiceOver was put off on 2026-12-12. In a dev copy of the
app, the window had been in Source mode, so the typing went to the editor.

## 6. PR sequence

1. The planner as a module the page does not import yet (PT1).
2. Protocol 10, the Swift fence and the editor write, driven only by tests (PT2, PT3).
3. The session, input handling and render guard behind an off-by-default development
   switch (PT6, PT11), then the actual-IME harness (PT4) as its own PR.
4. Undo routing and scroll sync (PT5, PT7).
5. Return, Shift-Return and empty blocks (PT13): the plans first, as a module the page
   does not import, then the page's side (part 2, protocol 12).
6. Pointer behavior, accessibility, latency evidence, and the user-facing setting (PT8,
   PT9, PT10, PT12).

Each PR leaves source-only, source+preview and WYSIWYG behavior unchanged while the switch
is off. Steps 1 to 5 are done; step 6 is not.

## 7. Owner decisions

All answered on 2026-12-06.

| ID | Question | Proposed default | Decision |
|---|---|---|---|
| D1 | How does editing start? | A click in editable text places the caret, as in Typora. No separate edit mode | As proposed |
| D2 | A click on a link inside editable text | Opens the link, as today. The caret reaches link text with the arrow keys | As proposed |
| D3 | Undo granularity for typing in the preview | One step per run of consecutive insertions, as typing in the editor behaves. The alternative, one step per character, needs no grouping code | As proposed |
| D4 | Does the editor follow an edit made in the preview? | No. Its caret stays; scroll sync behaves as today | As proposed |
| D5 | Deleting a block's last character | Refused in the first version. Removing the block is a structure edit | **Changed:** it removes the block, which follows from D6 (§2.10) |
| D6 | Return | Ends the session; no line ending is written | **Changed:** as in Typora. Return starts a new paragraph or list item, Shift-Return breaks the line (§2.10) |
| D7 | Release level | An Experimental setting, off by default, until every gate in §5 is checked | As proposed |
| D8 | iOS | Not in the first version | As proposed |
| D9 | Backspace at the start of a block that is not empty (asked after D6 changed) | Refused; ⌘Z undoes a Return | **Changed:** as in Typora. It joins the block to the one before it (§2.10) |
