# M4 Manual Checklist

Use this checklist before accepting M4 authoring-feature changes. Run it in a disposable Markdown
file inside a folder workspace so file switching and preview rendering are also covered.

## Setup

- [ ] Launch Plainsong from the current branch.
- [ ] Open a folder workspace that contains at least two Markdown files.
- [ ] Create or open a scratch Markdown file and make sure the preview pane is visible.

## List Continuation And Renumbering

- [ ] Type `- first`, press Enter, and confirm the next line starts with `- `.
- [ ] Press Enter again on the empty bullet and confirm the list marker is removed.
- [ ] Type `1. one`, press Enter, type `two`, and confirm the second marker is `2. `.
- [ ] In a numbered list with following items, press Enter after item 1 and confirm later items renumber.
- [ ] Select two list lines, press Tab, and confirm both lines indent together.
- [ ] Press Shift-Tab on the same selection and confirm both lines outdent together.

## Auto-Pairing And Wrap

- [ ] Type `(`, `[`, `{`, `"`, `_`, and `` ` `` at an empty caret and confirm each inserts a pair with the caret inside.
- [ ] Type the matching closing character before an existing closer and confirm the caret skips over it.
- [ ] Select text and type `*`; confirm the selection is wrapped as `*selected*`.
- [ ] Type a bare `*` at an empty caret and confirm it inserts a literal `*`.
- [ ] In an `.mdx` file, type `<` and confirm it inserts `<>` with the caret inside.
- [ ] In a `.md` file, type `<` and confirm it inserts a literal `<`.

## Code Fence Helper

On 2026-12-06 the Debug Mac app at `65d93ef` and the local #344 follow-up both passed
PR steps 1, 6, 7 and 8 with keyboard events. Enter on a bare opener placed the caret
inside a closed fence. Accepting `swift` and pressing Enter again did the same. The
selected language and “Language” label were readable in both appearances. Enter on an
existing opener added one newline, and a new opener above a labelled block closed
independently. The follow-up also preserved a later unclosed block and a subsequent
bare block. On this Mac, Control-Space is assigned to input-source switching. With
system shortcuts temporarily suspended for that keystroke, both builds listed all 18
language IDs.

On `65d93ef`, Enter changed `c` to `css`. After choosing `tsx` with ↓ and Enter,
typing `ts` and pressing Enter also inserted `tsx`. On the follow-up the same
keyboard sequences preserved `c` and `ts`.

- [ ] Type `` ``` `` at the start of a line and press Enter.
- [ ] Confirm Plainsong inserts a blank inner line plus a closing `` ``` `` fence and places the caret inside.
- [ ] In an existing fenced block, place the caret after the closing `` ``` `` and press Enter.
- [ ] Confirm only a normal newline is inserted; no extra closing fence appears.
- [ ] Type `` ```swift `` (dismiss the language list with Escape) and press Enter; confirm the fence closes with the caret inside.
- [ ] Place the caret at the end of an existing block's `` ```swift `` opening line and press Enter. Repeat with an unclosed block later in the document. Each press inserts one newline.
- [ ] Above an existing labelled code block, type `` ```js `` on a new line and press Enter; confirm the new fence closes and the block below keeps its own fences.

## Checkbox Toggle

- [ ] Type `- [ ] task`, place the caret on the line, and press Cmd-L.
- [ ] Confirm it changes to `- [x] task`.
- [ ] Select multiple checkbox lines and press Cmd-L.
- [ ] Confirm each selected checkbox toggles without changing unselected lines.
- [ ] Place the caret on `- task` and press Cmd-L.
- [ ] Confirm it changes to `- [ ] task`.

## Table Helper

- [ ] Type a small table with a header, separator, and one body row.
- [ ] Press Tab inside a body cell and confirm the selection moves to the next editable cell.
- [ ] Press Shift-Tab and confirm the selection moves to the previous editable cell.
- [ ] Press Enter at the end of a body row and confirm a new row is inserted.
- [ ] Use Format > Format Table or Option-Cmd-F and confirm pipes are aligned.

## Format Menu And Shortcuts

- [ ] Select text and use Format > Bold; confirm it wraps with `**`.
- [ ] Repeat with Cmd-B and confirm it toggles bold off.
- [ ] Verify Italic/Cmd-I, Strikethrough/Control-Cmd-X, Inline Code/Cmd-E, and Link/Cmd-K.
- [ ] Verify Heading 1-6 with Cmd-1 through Cmd-6, then Paragraph with Cmd-0.
- [ ] Verify Quote with Shift-Cmd-Q and Code Fence with Shift-Cmd-K.
- [ ] With two workspace windows open, focus an editor and run Cmd-B.
- [ ] Confirm the command applies to the focused editor; Phase 1 windows currently share one document state.
- [ ] Move focus to the sidebar or preview and run Cmd-B.
- [ ] Confirm the command no-ops rather than applying to a background editor.

## Completion Engine

- [ ] At the start of a new empty Markdown file, type `#`.
- [ ] Confirm completion suggestions include headings, quote/list/task snippets, a table, a fenced code block, and a frontmatter block.
- [ ] Type `#` on a non-top line and confirm the frontmatter block is not suggested.
- [ ] Type `` ``` `` and confirm no completion list opens; press Control-Space and confirm language suggestions include `swift`, `ts`, `python`, and `mermaid`.
- [ ] Type `` ```s `` and confirm the language list opens and narrows as more letters are typed (`` ```sw `` keeps `swift`).
- [ ] Type ````` ````s ````` and confirm the same list opens. Type `` ```foo`bar `` at the start of a line and confirm no list opens after the fourth backtick.
- [ ] With View > Appearance set to Light and then Dark, confirm the selected row of the list shows its language and "Language" in readable text.
- [ ] After `` ```sw ``, press ↓ to select `swift`, then press Enter twice. Confirm `` ```swift ``, a blank line with the caret, and a closing `` ``` ``.
- [ ] Type the full `` ```swift `` without selecting a completion. Confirm the list closes and one Enter closes the fence.
- [ ] Accept `tsx`, then type `` ```ts `` on a new opener and press Enter. Confirm `ts` stays `ts`. Repeat with `c`, `md` and `tex`.
- [ ] In a folder workspace, type `[post](` and confirm Markdown/MDX file paths and image paths are suggested.
- [ ] With path suggestions visible, press Option-Return or Option-Tab. Confirm the list closes and the editor inserts one newline or tab without accepting a suggestion. Repeat immediately after typing another path character.
- [ ] Type `[section](#` in a document with headings and confirm current-file heading anchors are suggested.
- [ ] Type `![](` and confirm only image paths are suggested.
- [ ] Type `:sm` and confirm emoji shortcode suggestions insert the Unicode emoji.
- [ ] Type `:smile:` with suggestions visible and press Return. Confirm the literal shortcode stays intact and a single newline follows it. Repeat with `:sm:` typed before the list appears.
- [ ] Inside an existing YAML frontmatter block, start a new key line and confirm built-in keys plus keys from sibling files are suggested.
- [ ] With key suggestions open, type `title:` yourself. Confirm the list closes and pressing Return or Tab keeps the colon without inserting an emoji.
- [ ] In an `.mdx` file with component imports, type `<` and confirm imported component names are suggested.
- [ ] In an `.mdx` file with `import type{Card}from'ui'` and `import {Button}from'ui'`, type `<`. Confirm only `Button` appears.
- [ ] Replace the type-only import with `import { * as Card } from 'ui'` and repeat. Confirm only `Button` appears.
- [ ] Select `old` in `[post](old)`, press Control-Space, then type `p`. Confirm the text becomes `[post](p)` with no suggestions. Repeat with Escape while Find is closed.
- [ ] With suggestions open for `:sm`, press Cmd-F and press Return in Find. Repeat with the sidebar search field. Confirm the focused field handles Return and the document stays unchanged.
- [ ] Switch to another window while suggestions are pending or visible. Confirm the list closes and stays closed on returning to the editor.
- [ ] With the list open in an unfinished link destination or an MDX opening tag, type the missing `)` or `>` and press Return immediately. Confirm exactly one newline follows the closer. Repeat with a paired closer already present.
- [ ] Start Traditional Chinese Zhuyin input while the emoji list is visible. Confirm the list closes, Control-Space cannot open it while text is marked, and choosing a character commits it once.
- [ ] Hold normal typing in a large document and confirm typing remains responsive while completion requests appear only for trigger contexts or Control-Space.

## Frontmatter Panel

- [ ] Open `Fixtures/kitchen-sink.md` or another Markdown file whose first bytes are `---` and whose frontmatter includes `title`, `date`, `tags`, `draft`, and at least one custom key.
- [ ] Edit `title` in the inspector (⌃⌘I) and confirm the source text changes while the body and custom key remain unchanged.
- [ ] Change `date` with the date picker and confirm the YAML value stays in `yyyy-MM-dd` form.
- [ ] Edit `tags` as comma-separated tokens and confirm the source rewrites only the `tags` key as a YAML list.
- [ ] Toggle `draft` and confirm it writes `true` or `false`.
- [ ] Open `Fixtures/broken-frontmatter.md` or create a file with malformed frontmatter such as `title: [broken`.
- [ ] Confirm the panel shows the raw YAML and error message, and that changing focus or saving does not rewrite the malformed block.

## Smart Paste

- [ ] Copy `https://example.com/post` to the clipboard, select non-empty text in the editor, and paste.
- [ ] Confirm the selection is replaced with `[selected text](https://example.com/post)`.
- [ ] Copy multiline text or plain text that is not a URL, select text, and paste.
- [ ] Confirm Plainsong falls through to normal paste instead of creating a link.
- [ ] Copy an image to the clipboard while editing a file inside a folder workspace.
- [ ] Paste and confirm Plainsong creates `assets/` next to the current file, writes the image there, and inserts `![](assets/<name>.png)`.
- [ ] Repeat with an existing asset name and confirm the new file is deduped with `-1` rather than overwriting.
- [ ] Try image paste in single-file mode and confirm it no-ops or falls through without crashing or writing outside a granted folder.

## Drag-In Image

- [ ] Drag an image file that is already inside the folder workspace onto the editor.
- [ ] Confirm Plainsong inserts a relative `![](path)` for the existing file and does not copy it.
- [ ] Drag an image file from outside the folder workspace onto the editor.
- [ ] Confirm Plainsong copies it into the current file's `assets/` folder and inserts `![](assets/<name>)`.
- [ ] Drag a duplicate-named external image and confirm the copied filename is deduped with `-1`, `-2`, and so on.
- [ ] Repeat from a Markdown file in a subdirectory and confirm the inserted path is relative to that file's directory.

## Preview And File-Switch Sanity

- [ ] Type a heading, list, checkbox, code fence, and table in the editor.
- [ ] Confirm the preview updates within the normal debounce interval and does not blank.
- [ ] Switch to another file in the sidebar, then switch back.
- [ ] Confirm the editor text, selection-sensitive commands, and preview still target the active file.
- [ ] Save the scratch file, close and reopen the workspace, and confirm the saved Markdown content is unchanged.
