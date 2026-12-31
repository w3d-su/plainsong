# Each document has its own selection in a window

A window keeps one editor view when it shows another file, and `MarkdownEditorView` kept one
selection for that view. With a word selected in `a.md`, opening `b.md` selected the characters at
the same place there. The next key or a paste replaced them, and autosave wrote the file.

`MarkdownEditorView` now keeps a selection per document, by binding ID (`EditorDocumentSelections`):

- A document that the window shows for the first time starts at 0, unless it is opened by a jump
  such as a search result.
- Going back to a document restores its selection. If its text became shorter meanwhile, the range
  is cut at the end of the text, as Reload already does.
- A jump selection is carried by its binding ID when a same-turn switch happens before the deferred
  selection binding write, so returning to the document restores the jump.
- Each window has its own selections.
- A selection written after a switch, for example when an input method composition ends late, still
  goes to the document it was made in.
- Text committed that late also stays with its own document, and so does the old text that the
  editor puts back when App refuses the edit. Both used to replace the highlight request of the
  document now shown, which then stayed unstyled until the next edit or scroll.
- An editor view without a binding ID has one selection, as before.

A selection lasts as long as App keeps the document open and the window keeps its editor. A file that
left the open sessions and is opened again gets a new binding ID and starts at 0. Nothing is saved
to disk.

This needs the rule that an update takes the editor's own latest selection (`project-reference.md`
§6.1). Without it, a second update in the same turn would read 0 and undo a window's first jump.

**No limit on the number of documents.** An entry is a range and an ID, it goes away with the editor
view, and opening a file adds none until the caret moves there. The cost to avoid was on typing.
Every key writes a selection, and with one plain dictionary each write copies all entries and
SwiftUI compares them: in a small optimized program on an M1 Pro, 13 µs with 100 entries and 0.14 to
0.2 ms with 1,000. The document written last is therefore kept outside the dictionary, and a write
takes 0.2 µs with any number of entries. This was measured apart from the app.

Alternatives:

- `.id(bindingID)` on the editor view: rejected. Every switch would build a new editor, and going
  back would still start at 0.
- Setting the selection to 0 whenever the whole text is replaced: rejected. Reload uses the same path
  and must keep the caret.
- Always starting at 0, also when going back: rejected. A writer who looks something up in another
  file would lose the place.
- Keeping the selection in App's document session: rejected. App would have to hold editor state, and
  once per window.
